import Foundation

// MARK: - A clip of a device's screen
//
// Each platform records its own screen: `simctl io recordVideo` writes the simulator's to a file on the Mac until it is
// interrupted, `screenrecord` writes an emulator's or a phone's to a file on the device for a number of seconds. Neither
// needs the simulator's window, or the Mac's permission to record the screen.

/// A program that records until it is asked to finish.
public struct DeviceRecording: Sendable {
    /// Ask it to finish, and wait until it has written its file.
    public let finish: @Sendable () async -> DeviceCommandResult

    public init(finish: @escaping @Sendable () async -> DeviceCommandResult) {
        self.finish = finish
    }
}

/// Starts a recording program, and answers once it has printed `started` (it is recording), or why it isn't.
public typealias DeviceRecorder = @Sendable (_ program: String, _ arguments: [String], _ started: String) async
    -> Result<DeviceRecording, DeviceError>

extension DeviceProcess {
    public static let record: DeviceRecorder = { program, arguments, started in
        let job = RecordingJob()
        if let problem = job.launch(program, arguments) { return .failure(DeviceError(problem)) }
        // The first recording of a simulator that has just booted takes a few seconds to begin. (One that says nothing
        // but goes on running is taken at its word: an empty file is noticed at the end.)
        for _ in 0..<200 {
            if job.isOver || Task.isCancelled || job.text.contains(started) { break }
            await RecordingJob.pause(0.05)
        }
        guard job.isOver || Task.isCancelled else {
            return .success(DeviceRecording(finish: { await job.finish() }))
        }
        let result = await job.finish()
        return .failure(DeviceError(Task.isCancelled ? "cancelled by user" : result.problem))
    }

    /// One recording program. It is ended with SIGINT, which is how it is told to close its file.
    private final class RecordingJob: @unchecked Sendable {
        private let lock = NSLock()
        private let process = Process()
        private let pipe = Pipe()
        private var said = Data()
        private var over = false
        /// Everything it printed has been read.
        private var silent = false

        var text: String { String(decoding: lock.withLock { said }, as: UTF8.self) }
        var isOver: Bool { lock.withLock { over } }
        private var isSilent: Bool { lock.withLock { silent } }

        /// Why it couldn't be started, or nil.
        func launch(_ program: String, _ arguments: [String]) -> String? {
            process.executableURL = URL(fileURLWithPath: program)
            process.arguments = arguments
            process.environment = DeviceProcess.environment()
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = pipe
            process.standardError = pipe
            pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    self?.saidAll()
                } else {
                    self?.heard(chunk)
                }
            }
            process.terminationHandler = { [weak self] _ in self?.ended() }
            do {
                try process.run()
                return nil
            } catch {
                pipe.fileHandleForReading.readabilityHandler = nil
                ended()
                return "\(URL(fileURLWithPath: program).lastPathComponent) didn't start: \(error.localizedDescription)"
            }
        }

        private func heard(_ chunk: Data) {
            lock.withLock { if said.count < 100_000 { said.append(chunk) } }
        }

        private func saidAll() { lock.withLock { silent = true } }

        private func ended() { lock.withLock { over = true } }

        /// SIGINT, then what stops a program that doesn't listen. Waits also when the task was cancelled: the program
        /// must not go on recording.
        func finish() async -> DeviceCommandResult {
            if !isOver { process.interrupt() }
            for turn in 0..<500 where !isOver {
                if turn == 300 { process.terminate() }
                await Self.pause(0.05)
            }
            guard isOver else {
                _ = kill(process.processIdentifier, SIGKILL)
                return DeviceCommandResult(status: -1, error: "it didn't finish writing the recording", timedOut: false)
            }
            // Its last words can arrive a moment after it has gone.
            for _ in 0..<10 where !isSilent { await Self.pause(0.05) }
            return DeviceCommandResult(status: process.terminationStatus, error: text)
        }

        static func pause(_ seconds: Double) async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) { done.resume() }
            }
        }
    }
}

extension DeviceHub {
    /// The kind of file `record` writes for a device.
    static func recordingExtension(_ device: DeviceInfo) -> String { device.platform == .ios ? "mov" : "mp4" }

    /// Record the device's screen into `file` for `seconds`, while `playing` acts on it (it is told when the recording
    /// began). Why it didn't work, or nil.
    func record(_ device: DeviceInfo, seconds: Double, to file: URL,
                playing: @escaping @Sendable (Date) async -> Void) async -> DeviceError? {
        switch device.platform {
        case .ios: return await iosRecord(device, seconds: seconds, to: file, playing: playing)
        case .android: return await androidRecord(device, seconds: seconds, to: file, playing: playing)
        }
    }

    private func iosRecord(_ device: DeviceInfo, seconds: Double, to file: URL,
                           playing: @escaping @Sendable (Date) async -> Void) async -> DeviceError? {
        guard let xcrun = toolbox().xcrun else { return DeviceError("xcrun isn't there: install Xcode") }
        let arguments = ["simctl", "io", device.id, "recordVideo", "--codec=h264", "--force", file.path]
        let recording: DeviceRecording
        switch await recorder(xcrun, arguments, "Recording started") {
        case .success(let started): recording = started
        case .failure(let error): return DeviceError("couldn't record \(device.name): \(error.message)")
        }
        let began = Date()
        await playing(began)
        let left = seconds + began.timeIntervalSinceNow
        if left > 0 { try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000)) }
        let result = await recording.finish()
        if Task.isCancelled { return DeviceError("cancelled by user") }
        guard Self.hasContent(file) else { return DeviceError("couldn't record \(device.name): \(result.problem)") }
        return nil
    }

    private func androidRecord(_ device: DeviceInfo, seconds: Double, to file: URL,
                               playing: @escaping @Sendable (Date) async -> Void) async -> DeviceError? {
        guard let adb = toolbox().adb else { return DeviceError("adb isn't there") }
        // (Whole seconds, and one more for what it takes to begin.)
        let limit = max(1, Int(seconds.rounded(.up))) + 1
        let remote = "/sdcard/" + file.lastPathComponent
        let record = ["-s", device.id, "shell", "screenrecord", "--time-limit", String(limit), "--bit-rate", "4000000", remote]
        async let recorded = run(adb, record, timeout: Double(limit) + 20)
        try? await Task.sleep(nanoseconds: 700_000_000)
        await playing(Date())
        let result = await recorded
        let remove = ["-s", device.id, "shell", "rm", "-f", remote]
        if Task.isCancelled {
            // Stopping adb doesn't stop the device: it writes its file until its time is up.
            let run = runner
            Task.detached {
                try? await Task.sleep(nanoseconds: UInt64(limit + 1) * 1_000_000_000)
                _ = await run(adb, remove, 20, nil)
            }
            return DeviceError("cancelled by user")
        }
        guard result.ok else {
            _ = await run(adb, remove)
            return DeviceError("couldn't record \(device.name): \(result.problem)")
        }
        let pull = await run(adb, ["-s", device.id, "pull", remote, file.path], timeout: 60)
        _ = await run(adb, remove)
        guard pull.ok, Self.hasContent(file) else {
            return DeviceError("couldn't fetch the recording from \(device.name): \(pull.problem)")
        }
        return nil
    }

    private static func hasContent(_ file: URL) -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber
        return (size?.intValue ?? 0) > 0
    }
}
