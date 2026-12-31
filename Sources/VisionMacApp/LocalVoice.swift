import AppKit
import CryptoKit
import Foundation
import VisionHarnessCore

// MARK: - App-managed local speech
//
// Setup alone may use the network: it downloads pinned Python packages, source and models below
// Application Support. Read Aloud and dictation spawn LocalVoiceRuntime.py with offline Hub flags;
// text/audio cross stdin or a temporary file, never a command line. Nothing is bundled in the repo
// except the small Python helper (bundle.sh copies it into Resources).

enum LocalVoiceEngine: String, CaseIterable, Sendable, Identifiable {
    case neutts
    case kitten
    case pocket
    case tinyasr

    var id: String { rawValue }
    var label: String {
        switch self {
        case .neutts: "NeuTTS Mini 1"
        case .kitten: "KittenTTS Nano"
        case .pocket: "Pocket TTS"
        case .tinyasr: "tinyASR"
        }
    }
    var summary: String {
        switch self {
        case .neutts: "Local multilingual speech. Setup installs Python and two CPU model files (~80 MB). Hugging Face terms and a read token are required for the initial gated download."
        case .kitten: "Local English ONNX speech with eight voices. Setup installs Python packages and a ~25 MB model; no account or GPU is needed."
        case .pocket: "Local streaming English neural speech with a roughly 200 ms first-audio target on Apple Silicon. Includes Vision's original Butler preset; setup needs no account or GPU."
        case .tinyasr: "Local streaming dictation with partial and final text. Setup downloads a ~32–38 MiB language model and builds the pinned Rust C library. No Apple Speech permission or network recognition is used."
        }
    }
}

struct LocalSpeechVoice: Equatable, Sendable, Identifiable {
    let id: String
    let label: String
    let language: String

    static let kitten = [
        LocalSpeechVoice(id: "Bella", label: "Bella", language: "en"),
        LocalSpeechVoice(id: "Jasper", label: "Jasper", language: "en"),
        LocalSpeechVoice(id: "Luna", label: "Luna", language: "en"),
        LocalSpeechVoice(id: "Bruno", label: "Bruno", language: "en"),
        LocalSpeechVoice(id: "Rosie", label: "Rosie", language: "en"),
        LocalSpeechVoice(id: "Hugo", label: "Hugo", language: "en"),
        LocalSpeechVoice(id: "Kiki", label: "Kiki", language: "en"),
        LocalSpeechVoice(id: "Leo", label: "Leo", language: "en"),
    ]
    static let neuTTS = [
        LocalSpeechVoice(id: "arthur", label: "Arthur · English (British)", language: "en"),
        LocalSpeechVoice(id: "nora", label: "Nora · English (American)", language: "en"),
        LocalSpeechVoice(id: "jonas", label: "Jonas · German", language: "de"),
        LocalSpeechVoice(id: "lena", label: "Lena · German", language: "de"),
        LocalSpeechVoice(id: "javier", label: "Javier · Spanish", language: "es"),
        LocalSpeechVoice(id: "valeria", label: "Valeria · Spanish", language: "es"),
        LocalSpeechVoice(id: "camille", label: "Camille · French", language: "fr"),
        LocalSpeechVoice(id: "louis", label: "Louis · French", language: "fr"),
        LocalSpeechVoice(id: "elise", label: "Elise · French", language: "fr"),
        LocalSpeechVoice(id: "giulia", label: "Giulia · Italian", language: "it"),
        LocalSpeechVoice(id: "luca", label: "Luca · Italian", language: "it"),
        LocalSpeechVoice(id: "minji", label: "Minji · Korean", language: "ko"),
        LocalSpeechVoice(id: "junho", label: "Junho · Korean", language: "ko"),
        LocalSpeechVoice(id: "rafael", label: "Rafael · Portuguese", language: "pt"),
        LocalSpeechVoice(id: "sofia", label: "Sofia · Portuguese", language: "pt"),
        LocalSpeechVoice(id: "wei", label: "Wei · Chinese", language: "zh"),
        LocalSpeechVoice(id: "lin", label: "Lin · Chinese", language: "zh"),
        LocalSpeechVoice(id: "jun", label: "Jun · Chinese", language: "zh"),
    ]

    static func options(for engine: LocalVoiceEngine) -> [LocalSpeechVoice] {
        switch engine {
        case .neutts: neuTTS
        case .kitten: kitten
        case .pocket, .tinyasr: []
        }
    }
}

struct LocalVoiceError: Error, LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct LocalVoiceStatus: Codable, Equatable, Sendable {
    let engine: String
    let ready: Bool
    let missing: [String]
    let detail: String
}

/// A fully specified child process. Tests can inspect this without running Python or touching the network.
struct LocalVoiceCommand: Equatable, Sendable {
    var executable: String
    var arguments: [String]
    var environment: [String: String]
}

enum LocalVoiceCommands {
    static let helperName = "LocalVoiceRuntime.py"

    static var defaultRoot: URL { AppPaths.support.appendingPathComponent("LocalVoice", isDirectory: true) }

    static func helperURL(bundle: Bundle = .main) -> URL {
        bundle.url(forResource: "LocalVoiceRuntime", withExtension: "py")
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(helperName)
    }

    static func venvPython(root: URL, engine: LocalVoiceEngine) -> String {
        root.appendingPathComponent("engines/\(engine.rawValue)/venv/bin/python").path
    }

    static func baseEnvironment(root: URL, extra: [String: String] = [:], token: String? = nil) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONNOUSERSITE"] = "1"
        environment["HF_HUB_DISABLE_TELEMETRY"] = "1"
        environment["DO_NOT_TRACK"] = "1"
        environment["NEUTTS_TELEMETRY"] = "0"
        environment["HF_HOME"] = root.appendingPathComponent("cache/huggingface").path
        environment["UV_CACHE_DIR"] = root.appendingPathComponent("cache/uv").path
        environment["UV_PYTHON_INSTALL_DIR"] = root.appendingPathComponent("python").path
        environment["PATH"] = [
            root.appendingPathComponent("bin").path,
            root.appendingPathComponent("rust/cargo/bin").path,
            NSHomeDirectory() + "/.local/bin", NSHomeDirectory() + "/.cargo/bin",
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin",
        ].joined(separator: ":")
        if let token, !token.isEmpty {
            environment["HF_TOKEN"] = token
        } else {
            environment.removeValue(forKey: "HF_TOKEN")
            environment.removeValue(forKey: "HUGGING_FACE_HUB_TOKEN")
        }
        environment.merge(extra) { _, new in new }
        return environment
    }

    static func offlineEnvironment(root: URL) -> [String: String] {
        baseEnvironment(root: root, extra: [
            "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1", "TOKENIZERS_PARALLELISM": "false",
        ])
    }

    static func pythonCandidates(root: URL, fileManager: FileManager = .default) -> [String] {
        let home = NSHomeDirectory()
        let candidates = [
            "/opt/homebrew/bin/python3.12", "/usr/local/bin/python3.12",
            "/opt/homebrew/bin/python3.11", "/usr/local/bin/python3.11",
            "/opt/homebrew/bin/python3.13", "/usr/local/bin/python3.13",
            "/opt/homebrew/bin/python3.10", "/usr/local/bin/python3.10",
            "/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3",
            home + "/.pyenv/shims/python3",
        ]
        return candidates.filter { fileManager.isExecutableFile(atPath: $0) }
    }

    static func uvCandidates(root: URL, fileManager: FileManager = .default) -> [String] {
        [root.appendingPathComponent("bin/uv").path, NSHomeDirectory() + "/.local/bin/uv",
         "/opt/homebrew/bin/uv", "/usr/local/bin/uv"].filter { fileManager.isExecutableFile(atPath: $0) }
    }

    private static func suffix(_ command: String, root: URL, engine: LocalVoiceEngine?, language: String?) -> [String] {
        var arguments = [command, "--root", root.path]
        if let engine { arguments += ["--engine", engine.rawValue] }
        if let language { arguments += ["--language", language] }
        return arguments
    }

    /// A Python 3 command for status/setup/tinyASR. With only uv present, `uv run` installs its
    /// managed Python during explicit setup; inference adds --offline so it cannot do so later.
    static func bootstrap(_ command: String, root: URL, engine: LocalVoiceEngine? = nil,
                          language: String? = nil, helper: URL? = nil, offline: Bool = false,
                          fileManager: FileManager = .default) throws -> LocalVoiceCommand {
        let arguments = suffix(command, root: root, engine: engine, language: language)
        if let python = pythonCandidates(root: root, fileManager: fileManager).first {
            return LocalVoiceCommand(executable: python,
                                     arguments: [(helper ?? helperURL()).path] + arguments,
                                     environment: offline ? offlineEnvironment(root: root) : baseEnvironment(root: root))
        }
        if let uv = uvCandidates(root: root, fileManager: fileManager).first {
            var prefix = ["run", "--python", "3.12", "--no-project"]
            if offline { prefix.append("--offline") }
            return LocalVoiceCommand(executable: uv, arguments: prefix + [(helper ?? helperURL()).path] + arguments,
                                     environment: offline ? offlineEnvironment(root: root) : baseEnvironment(root: root))
        }
        throw LocalVoiceError("Python 3 and uv were not found. Run setup: Vision can download a pinned uv and Python into its own Application Support folder.")
    }

    static func status(root: URL, engine: LocalVoiceEngine, language: String, helper: URL? = nil) throws -> LocalVoiceCommand {
        try bootstrap("status", root: root, engine: engine, language: language, helper: helper, offline: true)
    }

    static func setup(root: URL, engine: LocalVoiceEngine, language: String, token: String?,
                      helper: URL? = nil) throws -> LocalVoiceCommand {
        var command = try bootstrap("setup", root: root, engine: engine, language: language, helper: helper)
        command.environment = baseEnvironment(root: root, token: token)
        return command
    }

    static func tts(root: URL, engine: LocalVoiceEngine, textFile: URL, output: URL, voice: String,
                    language: String, speed: Double = 1, helper: URL? = nil) -> LocalVoiceCommand {
        let arguments = [helper?.path ?? helperURL().path, "tts", "--root", root.path,
                         "--engine", engine.rawValue, "--language", language,
                         "--text-file", textFile.path, "--output", output.path,
                         "--voice", voice, "--speed", String(speed)]
        return LocalVoiceCommand(executable: venvPython(root: root, engine: engine), arguments: arguments,
                                 environment: offlineEnvironment(root: root))
    }

    static func ttsService(root: URL, engine: LocalVoiceEngine, language: String,
                           helper: URL? = nil) -> LocalVoiceCommand {
        LocalVoiceCommand(executable: venvPython(root: root, engine: engine),
                          arguments: [(helper ?? helperURL()).path, "tts-service", "--root", root.path,
                                      "--engine", engine.rawValue, "--language", language],
                          environment: offlineEnvironment(root: root))
    }

    static func asr(root: URL, language: String, helper: URL? = nil) throws -> LocalVoiceCommand {
        try bootstrap("asr", root: root, engine: nil, language: language, helper: helper, offline: true)
    }

    static func transcribe(root: URL, input: URL, language: String, helper: URL? = nil) throws -> LocalVoiceCommand {
        var command = try bootstrap("transcribe", root: root, language: language, helper: helper, offline: true)
        command.arguments += ["--input", input.path]
        return command
    }

    static func validateTTS(engine: LocalVoiceEngine, text: String, voice: String, speed: Double) -> String? {
        guard engine != .tinyasr else { return "tinyASR is a dictation engine, not a speech voice." }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "There is no text to speak." }
        if text.count > 200_000 { return "Read Aloud text is too long (200,000 character limit)." }
        if voice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Choose a local voice." }
        if !speed.isFinite || !(0.5...2).contains(speed) { return "Speech speed must be between 0.5 and 2.0." }
        return nil
    }

    // Pinned uv bootstrap, used only when even a system Python is unavailable.
    static func uvAsset(machine: String = ProcessInfo.processInfo.machineArchitecture) -> (name: String, sha256: String)? {
        switch machine {
        case "arm64", "aarch64":
            return ("uv-aarch64-apple-darwin.tar.gz", "9f29a3f22aff771cb5695eb5e3f77e359177e6d09ea0278b0aa3928ec6b63fb1")
        case "x86_64":
            return ("uv-x86_64-apple-darwin.tar.gz", "07fdb9ee2c47f75a690aa112499a47795d16f4d4c6003e1fb039d129a7f75f45")
        default: return nil
        }
    }

    static func uvDownload(root: URL, asset: String) -> (curl: LocalVoiceCommand, archive: URL) {
        let archive = root.appendingPathComponent("downloads/\(asset)")
        let url = "https://github.com/astral-sh/uv/releases/download/0.14.0/\(asset)"
        return (LocalVoiceCommand(executable: "/usr/bin/curl",
                                  arguments: ["--fail", "--location", "--silent", "--show-error", "--output", archive.path, url],
                                  environment: baseEnvironment(root: root)), archive)
    }
}

private extension ProcessInfo {
    var machineArchitecture: String {
        var info = utsname()
        uname(&info)
        let capacity = MemoryLayout.size(ofValue: info.machine)
        return withUnsafePointer(to: &info.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
        }
    }
}

// MARK: - Secrets (only the initial gated NeuTTS download needs one)

enum LocalVoiceSecrets {
    static let service = "Vision.localVoice"
    static let huggingFaceAccount = "huggingface-read"

    static func token(store: any SecretStore) -> String? {
        let value = store.read(service: service, account: huggingFaceAccount)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    static func setToken(_ token: String?, store: any SecretStore) {
        let value = token?.trimmingCharacters(in: .whitespacesAndNewlines)
        store.write(value?.isEmpty == false ? value : nil, service: service, account: huggingFaceAccount)
    }

    static func tokenProblem(_ raw: String) -> String? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.isEmpty { return "Paste a Hugging Face READ token (it starts with hf_), or leave it blank to remove the saved one." }
        if token.contains(where: \.isWhitespace) { return "A token cannot contain spaces." }
        if !token.hasPrefix("hf_") || token.count < 12 { return "Hugging Face access tokens start with hf_. Check the whole token." }
        return nil
    }
}

// MARK: - Cancellable process

struct LocalVoiceOutput: Sendable {
    let status: Int32
    let standardOutput: String
    let standardError: String
}

/// Process plus line-oriented stdout. Cancellation kills the helper's process group: the helper
/// makes itself a group leader, so pip/cargo/rustup children stop too instead of becoming orphans.
final class LocalVoiceProcess: @unchecked Sendable {
    private let command: LocalVoiceCommand
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private let lock = NSLock()
    private let writeLock = NSLock()
    private var started = false
    private var finished: LocalVoiceOutput?
    private var waiters: [CheckedContinuation<LocalVoiceOutput, Never>] = []
    private var stdout = Data()
    private var stderr = Data()
    private var stdoutText = Data()
    private var stderrText = Data()
    private var cancelled = false
    private var onLine: (@Sendable (String) -> Void)?
    private var onErrorLine: (@Sendable (String) -> Void)?

    init(command: LocalVoiceCommand) { self.command = command }

    func start(onLine: (@Sendable (String) -> Void)? = nil,
               onErrorLine: (@Sendable (String) -> Void)? = nil) throws {
        try lock.withLock {
            if cancelled { throw CancellationError() }
            if started { throw LocalVoiceError("The local voice process was already started.") }
            started = true
            self.onLine = onLine
            self.onErrorLine = onErrorLine
            process.executableURL = URL(fileURLWithPath: command.executable)
            process.arguments = command.arguments
            process.environment = command.environment
            process.standardInput = input
            process.standardOutput = output
            process.standardError = errors
            process.terminationHandler = { [weak self] process in
                self?.terminated(status: process.terminationStatus)
            }
            do {
                try process.run()
                installReader(output.fileHandleForReading, error: false)
                installReader(errors.fileHandleForReading, error: true)
            } catch {
                started = false
                throw error
            }
        }
    }

    private func installReader(_ handle: FileHandle, error: Bool) {
        handle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                self?.received(data, error: error)
            }
        }
    }

    private func received(_ data: Data, error: Bool) {
        let lines: [String] = lock.withLock {
            if error { stderrText.append(data); stderr.append(data) } else { stdoutText.append(data); stdout.append(data) }
            // Copy after appending. Taking the local buffer first used to parse only the previous chunk, leaving every
            // ready/checkpoint line stranded in stdoutText while the model and UI appeared to hang.
            var bytes = error ? stderrText : stdoutText
            var result: [String] = []
            while let newline = bytes.firstIndex(of: 0x0a) {
                let line = bytes.prefix(upTo: newline)
                bytes.removeSubrange(...newline)
                result.append(String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if error { stderrText = bytes } else { stdoutText = bytes }
            return result
        }
        for line in lines where !line.isEmpty {
            if error { onErrorLine?(line) } else { onLine?(line) }
        }
    }

    private func terminated(status: Int32) {
        // The process has exited: drain anything between the last readability callback and EOF.
        output.fileHandleForReading.readabilityHandler = nil
        errors.fileHandleForReading.readabilityHandler = nil
        let outRest = output.fileHandleForReading.readDataToEndOfFile()
        let errRest = errors.fileHandleForReading.readDataToEndOfFile()
        if !outRest.isEmpty { received(outRest, error: false) }
        if !errRest.isEmpty { received(errRest, error: true) }
        let (result, waiting, trailingOut, trailingError): (LocalVoiceOutput, [CheckedContinuation<LocalVoiceOutput, Never>], String?, String?) = lock.withLock {
            let out = String(data: stdoutText, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let err = String(data: stderrText, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            stdoutText = Data()
            stderrText = Data()
            let result = LocalVoiceOutput(status: status, standardOutput: String(decoding: stdout, as: UTF8.self),
                                          standardError: String(decoding: stderr, as: UTF8.self))
            finished = result
            let waiting = waiters
            waiters = []
            return (result, waiting, out, err)
        }
        // Never call back under the lock: a tinyASR error callback cancels this same process.
        if let trailingOut, !trailingOut.isEmpty { onLine?(trailingOut) }
        if let trailingError, !trailingError.isEmpty { onErrorLine?(trailingError) }
        for waiter in waiting { waiter.resume(returning: result) }
        try? input.fileHandleForWriting.close()
    }

    func wait() async -> LocalVoiceOutput {
        await withCheckedContinuation { continuation in
            let result: LocalVoiceOutput? = lock.withLock {
                if let finished { return finished }
                waiters.append(continuation)
                return nil
            }
            if let result { continuation.resume(returning: result) }
        }
    }

    func send(_ message: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])
        try sendLine(data)
    }

    func sendLine(_ data: Data) throws {
        try writeLock.withLock {
            var line = data
            line.append(0x0a)
            try input.fileHandleForWriting.write(contentsOf: line)
        }
    }

    func closeInput() { try? input.fileHandleForWriting.close() }

    func cancel() {
        let pid: pid_t? = lock.withLock {
            cancelled = true
            return started && process.isRunning ? process.processIdentifier : nil
        }
        guard let pid else { return }
        // Negative pid targets the helper's group. It may not have called setpgid yet, so also try it directly.
        kill(-pid, SIGTERM)
        kill(pid, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.process.isRunning else { return }
            kill(-pid, SIGKILL)
            kill(pid, SIGKILL)
        }
    }

    static func run(_ command: LocalVoiceCommand,
                    onLine: (@Sendable (String) -> Void)? = nil,
                    onErrorLine: (@Sendable (String) -> Void)? = nil) async throws -> LocalVoiceOutput {
        let process = LocalVoiceProcess(command: command)
        return try await withTaskCancellationHandler {
            try process.start(onLine: onLine, onErrorLine: onErrorLine)
            let output = await process.wait()
            if output.status != 0 {
                let detail = output.standardError.split(whereSeparator: \.isNewline).suffix(4).joined(separator: "\n")
                throw LocalVoiceError(detail.isEmpty ? "Local voice helper exited with status \(output.status)." : detail)
            }
            return output
        } onCancel: {
            process.cancel()
        }
    }
}

// MARK: - Warm local TTS service

struct LocalTTSMessage: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case ready, audio(id: String, output: String), error(id: String?, message: String), other }
    let kind: Kind

    static func parse(_ line: String) throws -> LocalTTSMessage {
        guard let data = line.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { throw LocalVoiceError("Local speech returned an invalid message.") }
        switch type {
        case "ready": return .init(kind: .ready)
        case "audio":
            guard let id = object["id"] as? String, let output = object["output"] as? String else {
                throw LocalVoiceError("Local speech returned audio without a request id or file.")
            }
            return .init(kind: .audio(id: id, output: output))
        case "error":
            return .init(kind: .error(id: object["id"] as? String,
                                      message: object["message"] as? String ?? "Unknown local speech error"))
        default: return .init(kind: .other)
        }
    }
}

/// One persistent helper per selected voice engine. Requests are short chunks; playback of chunk one overlaps synthesis
/// of later chunks. Stopping a reading cancels its pending requests and the helper, while a completed reading leaves the
/// model warm for the next reply.
@MainActor
final class LocalTTSClient {
    private let command: LocalVoiceCommand
    private var process: LocalVoiceProcess?
    private var ready = false
    private var starting: Task<Void, Error>?
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var pending: [String: CheckedContinuation<URL, Error>] = [:]

    init(command: LocalVoiceCommand) { self.command = command }

    func synthesize(id: String = UUID().uuidString, text: String, voice: String, language: String,
                    speed: Double) async throws -> URL {
        if let problem = LocalVoiceCommands.validateTTS(engine: .kitten, text: text, voice: voice, speed: speed) {
            throw LocalVoiceError(problem)
        }
        try await startIfNeeded()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                do {
                    try process?.send(["op": "synthesize", "id": id, "text": text,
                                       "voice": voice, "language": language, "speed": speed])
                } catch {
                    pending.removeValue(forKey: id)
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelRequest(id) }
        }
    }

    private func startIfNeeded() async throws {
        if ready, process != nil { return }
        if let starting { return try await starting.value }
        let task = Task { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            let process = LocalVoiceProcess(command: self.command)
            self.process = process
            try process.start(onLine: { [weak self] line in
                Task { @MainActor in self?.received(line) }
            })
            Task { @MainActor [weak self] in
                let output = await process.wait()
                guard let self, self.process === process else { return }
                let detail = output.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
                self.fail(LocalVoiceError(detail.isEmpty ? "Local speech stopped (status \(output.status))." : detail))
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.readyContinuation = continuation
            }
        }
        starting = task
        do {
            try await task.value
            starting = nil
        } catch {
            starting = nil
            throw error
        }
    }

    private func received(_ line: String) {
        do {
            switch try LocalTTSMessage.parse(line).kind {
            case .ready:
                ready = true
                readyContinuation?.resume()
                readyContinuation = nil
            case .audio(let id, let output):
                pending.removeValue(forKey: id)?.resume(returning: URL(fileURLWithPath: output))
            case .error(let id, let message):
                if let id, let waiter = pending.removeValue(forKey: id) { waiter.resume(throwing: LocalVoiceError(message)) }
                else if id == nil { fail(LocalVoiceError(message)) }
            case .other: break
            }
        } catch { fail(error) }
    }

    private func cancelRequest(_ id: String) {
        pending.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    func cancel() {
        readyContinuation?.resume(throwing: CancellationError())
        readyContinuation = nil
        let waiters = pending
        pending.removeAll()
        for (_, waiter) in waiters { waiter.resume(throwing: CancellationError()) }
        process?.cancel()
        process = nil
        ready = false
        starting?.cancel()
        starting = nil
    }

    private func fail(_ error: Error) {
        readyContinuation?.resume(throwing: error)
        readyContinuation = nil
        let waiters = pending
        pending.removeAll()
        for (_, waiter) in waiters { waiter.resume(throwing: error) }
        process = nil
        ready = false
    }
}

// MARK: - tinyASR live client

struct LocalASRMessage: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case ready, text(String, final: Bool), endOfTurn(String), checkpoint(String), done(String), error(String), other }
    let kind: Kind

    static func parse(_ line: String) throws -> LocalASRMessage {
        guard let data = line.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { throw LocalVoiceError("tinyASR returned an invalid message.") }
        switch type {
        case "ready": return LocalASRMessage(kind: .ready)
        case "text":
            guard let text = object["text"] as? String else { throw LocalVoiceError("tinyASR returned text without a transcript.") }
            return LocalASRMessage(kind: .text(text, final: object["final"] as? Bool ?? false))
        case "eou":
            guard let text = object["text"] as? String else { throw LocalVoiceError("tinyASR end-of-turn returned no transcript.") }
            return LocalASRMessage(kind: .endOfTurn(text))
        case "checkpoint":
            guard let text = object["text"] as? String else { throw LocalVoiceError("tinyASR checkpoint returned no transcript.") }
            return LocalASRMessage(kind: .checkpoint(text))
        case "done":
            guard let text = object["text"] as? String else { throw LocalVoiceError("tinyASR finished without a transcript.") }
            return LocalASRMessage(kind: .done(text))
        case "error": return LocalASRMessage(kind: .error(object["message"] as? String ?? "Unknown tinyASR error"))
        default: return LocalASRMessage(kind: .other)
        }
    }

    static func audioMessage(_ pcm: Data) throws -> [String: Any] {
        guard !pcm.isEmpty, pcm.count % 4 == 0 else { throw LocalVoiceError("tinyASR audio must be nonempty little-endian float32 samples.") }
        guard pcm.count <= 4 * 16_000 * 30 else { throw LocalVoiceError("A tinyASR audio chunk exceeds 30 seconds.") }
        return ["op": "push", "audio": pcm.base64EncodedString()]
    }
}

final class LocalASRClient: @unchecked Sendable {
    private let process: LocalVoiceProcess
    private let lock = NSLock()
    private let onText: @Sendable (String, Bool) -> Void
    private let onCheckpoint: @Sendable (String) -> Void
    private let onEndOfTurn: @Sendable (String) -> Void
    private let onError: @Sendable (String) -> Void
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var finishContinuation: CheckedContinuation<String, Error>?
    private var ready = false
    private var done = false
    private var latest = ""
    private var failure: Error?

    init(command: LocalVoiceCommand, onText: @escaping @Sendable (String, Bool) -> Void,
         onCheckpoint: @escaping @Sendable (String) -> Void = { _ in },
         onEndOfTurn: @escaping @Sendable (String) -> Void = { _ in },
         onError: @escaping @Sendable (String) -> Void = { _ in }) {
        process = LocalVoiceProcess(command: command)
        self.onText = onText
        self.onCheckpoint = onCheckpoint
        self.onEndOfTurn = onEndOfTurn
        self.onError = onError
    }

    func start() async throws {
        try await withTaskCancellationHandler {
            try process.start(onLine: { [weak self] in self?.received($0) })
            Task { [weak self, process] in
                let output = await process.wait()
                guard let self, self.lock.withLock({ !self.done }) else { return }
                let detail = output.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
                self.failed(LocalVoiceError(detail.isEmpty ? "tinyASR stopped before finishing (status \(output.status))." : detail))
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let immediate: Result<Void, Error>? = lock.withLock {
                    if let failure { return .failure(failure) }
                    if ready { return .success(()) }
                    readyContinuation = continuation
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: { [process] in process.cancel() }
    }

    func push(_ pcm: Data) {
        do {
            let message = try LocalASRMessage.audioMessage(pcm)
            guard lock.withLock({ ready && !done && failure == nil }) else { return }
            try process.send(message)
        } catch {
            failed(error)
        }
    }

    /// Commit the current utterance but keep both the acoustic session and process alive for the next one.
    func checkpoint() {
        do {
            guard lock.withLock({ ready && !done && failure == nil }) else { return }
            try process.send(["op": "checkpoint"])
        } catch { failed(error) }
    }

    func finish() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                let immediate: Result<String, Error>? = lock.withLock {
                    if let failure { return .failure(failure) }
                    if done { return .success(latest) }
                    finishContinuation = continuation
                    return nil
                }
                if let immediate { continuation.resume(with: immediate); return }
                do {
                    try process.send(["op": "finish"])
                    process.closeInput()
                } catch {
                    failed(error)
                }
            }
        } onCancel: { [process] in process.cancel() }
    }

    private func received(_ line: String) {
        do {
            switch try LocalASRMessage.parse(line).kind {
            case .ready:
                let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
                    ready = true
                    let value = readyContinuation
                    readyContinuation = nil
                    return value
                }
                continuation?.resume()
            case .text(let text, _):
                lock.withLock { latest = text }
                onText(text, false)
            case .endOfTurn(let text): onEndOfTurn(text)
            case .checkpoint(let text):
                lock.withLock { latest = "" }
                onCheckpoint(text)
            case .done(let text):
                let continuation: CheckedContinuation<String, Error>? = lock.withLock {
                    latest = text
                    done = true
                    let value = finishContinuation
                    finishContinuation = nil
                    return value
                }
                onText(text, true)
                continuation?.resume(returning: text)
            case .error(let message): failed(LocalVoiceError(message))
            case .other: break
            }
        } catch { failed(error) }
    }

    private func failed(_ error: Error) {
        let (readyWait, finishWait, shouldNotify): (CheckedContinuation<Void, Error>?, CheckedContinuation<String, Error>?, Bool) = lock.withLock {
            if failure != nil || done { return (nil, nil, false) }
            failure = error
            let pair = (readyContinuation, finishContinuation)
            readyContinuation = nil
            finishContinuation = nil
            return (pair.0, pair.1, true)
        }
        readyWait?.resume(throwing: error)
        finishWait?.resume(throwing: error)
        if shouldNotify {
            process.cancel()
            onError(error.localizedDescription)
        }
    }

    func cancel() {
        // Resume start/finish waiters before terminating; marking done alone used to strand them on process exit.
        failed(CancellationError())
        process.cancel()
    }
}

// MARK: - Observable setup/status used by Voice settings

struct LocalVoiceUIState: Equatable {
    var ready = false
    var checking = false
    var installing = false
    var detail = "Not checked yet."
    var log: [String] = []
}

@MainActor
@Observable
final class LocalVoiceManager {
    static let shared = LocalVoiceManager()

    private(set) var states: [LocalVoiceEngine: LocalVoiceUIState] = [:]
    @ObservationIgnored private var setupTask: Task<Void, Never>?
    @ObservationIgnored private var setupProcess: LocalVoiceProcess?
    @ObservationIgnored private let root: URL
    @ObservationIgnored private let secrets: any SecretStore

    init(root: URL = LocalVoiceCommands.defaultRoot, secrets: any SecretStore = AppSecrets.keychain) {
        self.root = root
        self.secrets = secrets
    }

    func state(for engine: LocalVoiceEngine) -> LocalVoiceUIState { states[engine] ?? LocalVoiceUIState() }
    var isInstalling: Bool { setupTask != nil }

    func refresh(_ engine: LocalVoiceEngine, language: String) async {
        guard !isInstalling else { return }
        var state = state(for: engine)
        state.checking = true
        states[engine] = state
        do {
            if engine == .pocket {
                let output = try await LocalVoiceProcess.run(try PocketVoiceCommands.status(root: root))
                let status = try PocketVoiceCommands.status(from: output.standardOutput)
                states[engine] = LocalVoiceUIState(ready: status.ready, checking: false, installing: false,
                                                   detail: status.detail, log: state.log)
                return
            }
            let output = try await LocalVoiceProcess.run(try LocalVoiceCommands.status(root: root, engine: engine, language: language))
            if let status = try Self.status(from: output.standardOutput)[engine.rawValue] {
                states[engine] = LocalVoiceUIState(ready: status.ready, checking: false, installing: false,
                                                   detail: status.detail, log: state.log)
            } else {
                throw LocalVoiceError("The local voice helper returned no status for \(engine.label).")
            }
        } catch {
            state.checking = false
            state.ready = false
            state.detail = error.localizedDescription
            states[engine] = state
        }
    }

    func setup(_ engine: LocalVoiceEngine, language: String) {
        guard setupTask == nil else { return }
        states[engine] = LocalVoiceUIState(ready: false, checking: false, installing: true,
                                           detail: "Preparing \(engine.label)…", log: [])
        setupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var failure: String?
            do {
                let token = engine == .neutts ? LocalVoiceSecrets.token(store: self.secrets) : nil
                let command: LocalVoiceCommand
                do {
                    command = engine == .pocket
                        ? try PocketVoiceCommands.setup(root: self.root)
                        : try LocalVoiceCommands.setup(root: self.root, engine: engine, language: language, token: token)
                } catch {
                    // No Python and no uv: bootstrap uv with curl/tar, then uv installs Python.
                    try await self.installUV()
                    command = engine == .pocket
                        ? try PocketVoiceCommands.setup(root: self.root)
                        : try LocalVoiceCommands.setup(root: self.root, engine: engine, language: language, token: token)
                }
                let process = LocalVoiceProcess(command: command)
                self.setupProcess = process
                let output = try await withTaskCancellationHandler {
                    try process.start(onLine: { line in
                        Task { @MainActor [weak self] in self?.setupLine(line, engine: engine, failure: nil) }
                    }, onErrorLine: { line in
                        Task { @MainActor [weak self] in self?.appendLog(line, engine: engine, secret: token) }
                    })
                    return await process.wait()
                } onCancel: { process.cancel() }
                if Task.isCancelled { throw CancellationError() }
                if output.status != 0 {
                    failure = Self.errorLine(output.standardOutput) ?? output.standardError
                    if failure?.isEmpty != false { failure = "Setup exited with status \(output.status)." }
                    throw LocalVoiceError(failure!)
                }
                guard !Task.isCancelled else { return }
                await self.refreshAfterSetup(engine, language: language)
            } catch is CancellationError {
                // Stop is an expected outcome; leave a useful retry message rather than an error alert.
                var state = self.state(for: engine)
                state.installing = false
                state.detail = "Setup stopped. Nothing outside Vision's Local Voice folder was changed; Run Setup retries it."
                self.states[engine] = state
            } catch {
                failure = error.localizedDescription
                var state = self.state(for: engine)
                state.installing = false
                state.ready = false
                state.detail = failure ?? "Setup failed."
                self.states[engine] = state
            }
            self.setupProcess = nil
            self.setupTask = nil
        }
    }

    private func refreshAfterSetup(_ engine: LocalVoiceEngine, language: String) async {
        // setupTask is non-nil, so refresh's normal guard would skip it.
        do {
            if engine == .pocket {
                let output = try await LocalVoiceProcess.run(try PocketVoiceCommands.status(root: root))
                let status = try PocketVoiceCommands.status(from: output.standardOutput)
                states[engine] = LocalVoiceUIState(ready: status.ready, checking: false, installing: false,
                                                   detail: status.detail, log: state(for: engine).log)
                return
            }
            let output = try await LocalVoiceProcess.run(try LocalVoiceCommands.status(root: root, engine: engine, language: language))
            if let status = try Self.status(from: output.standardOutput)[engine.rawValue] {
                states[engine] = LocalVoiceUIState(ready: status.ready, checking: false, installing: false,
                                                   detail: status.detail, log: state(for: engine).log)
            } else {
                throw LocalVoiceError("The local voice helper returned no status for \(engine.label).")
            }
        } catch {
            var state = self.state(for: engine)
            state.installing = false
            state.detail = "Installed, but checking it failed: \(error.localizedDescription)"
            states[engine] = state
        }
    }

    private func setupLine(_ line: String, engine: LocalVoiceEngine, failure: String?) {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            appendLog(line, engine: engine, secret: nil)
            return
        }
        if object["type"] as? String == "log", let message = object["message"] as? String {
            appendLog(message, engine: engine, secret: nil)
        } else if object["type"] as? String == "error", let message = object["message"] as? String {
            var state = state(for: engine)
            state.detail = message
            states[engine] = state
            appendLog(message, engine: engine, secret: nil)
        }
    }

    private func appendLog(_ line: String, engine: LocalVoiceEngine, secret: String?) {
        var state = state(for: engine)
        var line = line
        if let secret, !secret.isEmpty { line = line.replacingOccurrences(of: secret, with: "••••") }
        state.log = Array((state.log + [line]).suffix(80))
        states[engine] = state
    }

    func cancelSetup() {
        setupTask?.cancel()
        setupProcess?.cancel()
    }

    func revealFiles() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(root)
    }

    private func installUV() async throws {
        guard let asset = LocalVoiceCommands.uvAsset() else {
            throw LocalVoiceError("Automatic Python setup is unavailable on this processor. Install Python 3.10–3.13 and retry.")
        }
        let item = LocalVoiceCommands.uvDownload(root: root, asset: asset.name)
        try FileManager.default.createDirectory(at: item.archive.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try await LocalVoiceProcess.run(item.curl)
        let digest = SHA256.hash(data: try Data(contentsOf: item.archive)).map { String(format: "%02x", $0) }.joined()
        guard digest == asset.sha256 else { throw LocalVoiceError("The uv download failed its SHA-256 check.") }
        let extraction = root.appendingPathComponent("downloads/uv-bootstrap", isDirectory: true)
        try? FileManager.default.removeItem(at: extraction)
        try FileManager.default.createDirectory(at: extraction, withIntermediateDirectories: true)
        _ = try await LocalVoiceProcess.run(LocalVoiceCommand(executable: "/usr/bin/tar",
            arguments: ["-xzf", item.archive.path, "-C", extraction.path], environment: LocalVoiceCommands.baseEnvironment(root: root)))
        guard let found = FileManager.default.enumerator(at: extraction, includingPropertiesForKeys: nil)?.first(where: {
            ($0 as? URL)?.lastPathComponent == "uv"
        }) as? URL else { throw LocalVoiceError("The uv archive did not contain uv.") }
        let destination = root.appendingPathComponent("bin/uv")
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.copyItem(at: found, to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
    }

    static func status(from output: String) throws -> [String: LocalVoiceStatus] {
        for line in output.split(whereSeparator: \.isNewline).reversed() {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["type"] as? String == "status" else { continue }
            if let engines = object["engines"] {
                return try JSONDecoder().decode([String: LocalVoiceStatus].self,
                                                from: JSONSerialization.data(withJSONObject: engines))
            }
            if object["engine"] != nil {
                let status = try JSONDecoder().decode(LocalVoiceStatus.self, from: data)
                return [status.engine: status]
            }
        }
        throw LocalVoiceError("The local voice helper returned malformed status.")
    }

    static func errorLine(_ output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline).reversed() {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["type"] as? String == "error" else { continue }
            return object["message"] as? String
        }
        return nil
    }
}
