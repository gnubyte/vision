import Foundation
import Darwin

// MARK: - Running the device programs (xcrun simctl, adb, emulator, idb, axe)
//
// Every device action is a program run with arguments — no shell in between, so a device name or a URL can't turn into
// a command. The hub runs them through a `DeviceCommandRunner`, so tests stand in for the real programs.

/// What one run of a program gave back: its exit status, its standard output as bytes (a screenshot is binary) and its
/// standard error as text.
public struct DeviceCommandResult: Sendable, Equatable {
    public var status: Int32
    public var output: Data
    public var error: String
    public var timedOut: Bool

    public init(status: Int32, output: Data = Data(), error: String = "", timedOut: Bool = false) {
        self.status = status
        self.output = output
        self.error = error
        self.timedOut = timedOut
    }

    /// A finished run with text output (for tests and stand-ins).
    public static func text(_ text: String, status: Int32 = 0, error: String = "") -> DeviceCommandResult {
        DeviceCommandResult(status: status, output: Data(text.utf8), error: error)
    }

    public var text: String { String(decoding: output, as: UTF8.self) }
    public var ok: Bool { status == 0 && !timedOut }

    /// What went wrong, for a message: standard error, or the output when that is empty, on one short line.
    public var problem: String {
        if timedOut { return "it took too long and was stopped" }
        let source = error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? text : error
        let line = source.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .prefix(3)
            .joined(separator: " · ")
        if line.isEmpty { return "it exited with status \(status)" }
        return line.count > 300 ? String(line.prefix(299)) + "…" : line
    }
}

/// Runs `program` (an absolute path) with `arguments`, feeding `input` to its standard input, and waits for it — at
/// most `timeout` seconds, then it is stopped.
public typealias DeviceCommandRunner = @Sendable (_ program: String, _ arguments: [String], _ timeout: TimeInterval,
                                                  _ input: Data?) async -> DeviceCommandResult

/// Starts `program` and leaves it running (the emulator), its output going to `log`. Returns why it couldn't start, or
/// nil.
public typealias DeviceLauncher = @Sendable (_ program: String, _ arguments: [String], _ log: URL) -> String?

/// The real runner and launcher.
public enum DeviceProcess {
    /// The most standard output kept (a tablet's screenshot is a few MB; a long log can be more).
    static let maxOutput = 64 * 1024 * 1024

    /// Nothing waits on a thread while the program runs (a screenshot or a build can take a while, and many
    /// chats may be running them): its exit and its pipes finish the call. Cancelling the task stops the program.
    public static let run: DeviceCommandRunner = { program, arguments, timeout, input in
        let job = Job(program: program, arguments: arguments, timeout: timeout, input: input)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                job.start { continuation.resume(returning: $0) }
            }
        } onCancel: {
            job.cancel()
        }
    }

    public static let launch: DeviceLauncher = { program, arguments, log in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.environment = environment()
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = FileHandle.nullDevice
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let handle = try? FileHandle(forWritingTo: log)
        if let handle {
            process.standardOutput = handle
            process.standardError = handle
        } else {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        // The program has its own copy of the log's file once it runs; this one is closed either way.
        defer { try? handle?.close() }
        do {
            try process.run()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// This app's environment with the folders where Homebrew, pip and the Android SDK put their programs on PATH (an
    /// app opened from the Finder gets only /usr/bin:/bin:/usr/sbin:/sbin, and idb needs to find idb_companion). The
    /// Android SDK's own adb comes first (another adb, of another version, restarts the adb server), ANDROID_HOME is
    /// set when it isn't, and ANDROID_SERIAL and ANDROID_LOG_TAGS are left out: they would quietly pick the device or
    /// filter the logs the tools read.
    static func environment(base: [String: String] = ProcessInfo.processInfo.environment,
                            home: String = NSHomeDirectory(),
                            isDirectory: (String) -> Bool = { DeviceProcess.isDirectory($0) }) -> [String: String] {
        var env = base
        env.removeValue(forKey: "ANDROID_SERIAL")
        env.removeValue(forKey: "ANDROID_LOG_TAGS")
        var directories = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            .split(separator: ":", omittingEmptySubsequences: true).map(String.init)
        if let sdk = DeviceToolbox.androidSDKCandidates(environment: env, home: home).first(where: { isDirectory($0) }) {
            if (env["ANDROID_HOME"] ?? "").trimmingCharacters(in: .whitespaces).isEmpty { env["ANDROID_HOME"] = sdk }
            let own = [sdk + "/platform-tools", sdk + "/emulator"]
            directories.removeAll { own.contains($0) }
            directories.insert(contentsOf: own, at: 0)
        }
        for extra in DeviceToolbox.extraDirectories(home: home) where !directories.contains(extra) {
            directories.append(extra)
        }
        env["PATH"] = directories.joined(separator: ":")
        if (env["HOME"] ?? "").isEmpty { env["HOME"] = home }
        return env
    }

    static func isDirectory(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    /// Output gathered from both pipes as it arrives (reading as it comes keeps a large screenshot from filling the
    /// pipe and stalling the program).
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data()
        private var err = Data()

        func add(_ chunk: Data, error: Bool) {
            lock.lock(); defer { lock.unlock() }
            if error {
                if err.count < 1_000_000 { err.append(chunk) }
            } else if out.count < DeviceProcess.maxOutput {
                out.append(chunk)
            }
        }

        var result: (Data, Data) {
            lock.lock(); defer { lock.unlock() }
            return (out, err)
        }
    }

    /// A program's input, written on a thread of its own: a program that never reads it can still be stopped in time.
    private final class InputFeed: @unchecked Sendable {
        private let handle: FileHandle
        private let data: Data

        init(handle: FileHandle, data: Data) {
            self.handle = handle
            self.data = data
        }

        func write() {
            let fd = handle.fileDescriptor
            // A program that exited before reading must fail the write with EPIPE, not kill the app with SIGPIPE.
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                    if written > 0 {
                        offset += written
                    } else if written < 0 && errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }
            try? handle.close()
        }
    }

    /// Signals a program, and the process group it leads when it leads one (so what it started goes too). No other
    /// group can have that id while the program lives, and killpg fails harmlessly when there is no such group.
    fileprivate static func send(_ sig: Int32, to pid: Int32) {
        guard pid > 0 else { return }
        _ = killpg(pid, sig)
        _ = kill(pid, sig)
    }

    /// The same run, waiting for it on the calling thread (finding the toolbox, once).
    static func runBlocking(_ program: String, _ arguments: [String], timeout: TimeInterval,
                            input: Data?) -> DeviceCommandResult {
        let job = Job(program: program, arguments: arguments, timeout: timeout, input: input)
        let done = DispatchSemaphore(value: 0)
        let box = ResultBox()
        job.start { result in
            box.set(result)
            done.signal()
        }
        done.wait()
        return box.get() ?? DeviceCommandResult(status: -1, error: "it didn't finish")
    }

    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: DeviceCommandResult?
        func set(_ result: DeviceCommandResult) { lock.lock(); value = result; lock.unlock() }
        func get() -> DeviceCommandResult? { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// One run of a program. Its state is touched only on its own serial queue; the pipes' handlers and the
    /// termination handler hop onto it. The time limit is a deadline on that queue, not a thread waiting.
    private final class Job: @unchecked Sendable {
        private let program: String
        private let arguments: [String]
        private let timeout: TimeInterval
        private let input: Data?
        private let queue = DispatchQueue(label: "vision.device.run", qos: .userInitiated)
        private let collector = Collector()

        private var process: Process?
        private var outPipe: Pipe?
        private var errPipe: Pipe?
        private var completion: (@Sendable (DeviceCommandResult) -> Void)?
        private var launched = false
        private var terminated = false
        private var timedOut = false
        private var stopping = false
        private var cancelled = false
        private var outClosed = false
        private var errClosed = false

        init(program: String, arguments: [String], timeout: TimeInterval, input: Data?) {
            self.program = program
            self.arguments = arguments
            self.timeout = timeout
            self.input = input
        }

        func start(completion: @escaping @Sendable (DeviceCommandResult) -> Void) {
            queue.async { [self] in
                self.completion = completion
                if cancelled {
                    complete(DeviceCommandResult(status: -1, error: "it was stopped before it started"))
                    return
                }
                launch()
            }
        }

        func cancel() {
            queue.async { [self] in
                cancelled = true
                if launched && !terminated { stop() }
            }
        }

        private func launch() {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: program)
            process.arguments = arguments
            process.environment = DeviceProcess.environment()
            // An app opened from the Finder runs in /, where nothing may be written.
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe
            let inPipe: Pipe? = input == nil ? nil : Pipe()
            if let inPipe {
                process.standardInput = inPipe
            } else {
                process.standardInput = FileHandle.nullDevice
            }
            let collector = collector
            outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    guard let self else { return }
                    self.queue.async { self.pipeClosed(error: false) }
                } else {
                    collector.add(chunk, error: false)
                }
            }
            errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    guard let self else { return }
                    self.queue.async { self.pipeClosed(error: true) }
                } else {
                    collector.add(chunk, error: true)
                }
            }
            process.terminationHandler = { [weak self] _ in
                guard let self else { return }
                self.queue.async { self.processEnded() }
            }
            self.process = process
            self.outPipe = outPipe
            self.errPipe = errPipe
            do {
                try process.run()
            } catch {
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                process.terminationHandler = nil
                complete(DeviceCommandResult(status: -1, error: "\(URL(fileURLWithPath: program).lastPathComponent) didn't start: \(error.localizedDescription)"))
                return
            }
            launched = true
            if let inPipe, let input {
                let feed = InputFeed(handle: inPipe.fileHandleForWriting, data: input)
                Thread.detachNewThread { feed.write() }
            }
            queue.asyncAfter(deadline: .now() + max(1, timeout)) { [self] in
                guard completion != nil, !terminated else { return }
                timedOut = true
                stop()
            }
            if cancelled { stop() }
        }

        /// TERM, then KILL two seconds later; a program that still hasn't ended two seconds after that is given
        /// up on (it has no status to read).
        private func stop() {
            guard !stopping, let pid = process?.processIdentifier else { return }
            stopping = true
            DeviceProcess.send(SIGTERM, to: pid)
            queue.asyncAfter(deadline: .now() + 2) { [self] in
                guard !terminated else { return }
                DeviceProcess.send(SIGKILL, to: pid)
                queue.asyncAfter(deadline: .now() + 2) { [self] in
                    if !terminated { finish() }
                }
            }
        }

        private func processEnded() {
            terminated = true
            if outClosed && errClosed { finish(); return }
            // The rest of the output: both pipes reach their end once everything holding them has let go. A
            // daemon the program started could hold them for good, so this waits a few seconds at most.
            queue.asyncAfter(deadline: .now() + (timedOut ? 1 : 5)) { [self] in finish() }
        }

        private func pipeClosed(error: Bool) {
            if error { errClosed = true } else { outClosed = true }
            if terminated && outClosed && errClosed { finish() }
        }

        private func finish() {
            guard completion != nil else { return }
            outPipe?.fileHandleForReading.readabilityHandler = nil
            errPipe?.fileHandleForReading.readabilityHandler = nil
            let (out, err) = collector.result
            // A program killed by a signal reports 128 + the signal, as a shell does. (A program still running
            // after the timeout has no status to read.)
            var status: Int32 = -1
            if !timedOut, terminated, let process {
                status = process.terminationReason == .uncaughtSignal ? 128 + process.terminationStatus : process.terminationStatus
            }
            process?.terminationHandler = nil
            complete(DeviceCommandResult(status: status, output: out, error: String(decoding: err, as: UTF8.self), timedOut: timedOut))
        }

        private func complete(_ result: DeviceCommandResult) {
            guard let completion else { return }
            self.completion = nil
            completion(result)
        }
    }
}

// MARK: - Where the programs are

/// The programs the device tools use, found once. iOS: `xcrun` (simctl comes with Xcode) and, when installed, idb or
/// AXe, which tap and read the screen without moving the mouse. Android: adb and the emulator from the SDK
/// (ANDROID_HOME, ANDROID_SDK_ROOT, or where Android Studio puts it: ~/Library/Android/sdk), or an adb on PATH.
public struct DeviceToolbox: Sendable, Equatable {
    /// /usr/bin/xcrun, when Xcode's simctl is there to run through it.
    public var xcrun: String?
    public var adb: String?
    public var emulator: String?
    public var idb: String?
    public var axe: String?
    /// The Android SDK the adb came from (nil for an adb found on PATH).
    public var androidSDK: String?
    /// Xcode's developer folder in use (DEVELOPER_DIR, else what `xcode-select -p` prints): simctl and, up to Xcode
    /// 26, the Simulator app are in it.
    public var developer: String?

    public init(xcrun: String? = nil, adb: String? = nil, emulator: String? = nil, idb: String? = nil,
                axe: String? = nil, androidSDK: String? = nil, developer: String? = nil) {
        self.xcrun = xcrun
        self.adb = adb
        self.emulator = emulator
        self.idb = idb
        self.axe = axe
        self.androidSDK = androidSDK
        self.developer = developer
    }

    /// Folders a GUI app doesn't have on PATH but developer tools live in.
    static func extraDirectories(home: String) -> [String] {
        ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin",
         home + "/Library/Android/sdk/platform-tools", home + "/Library/Android/sdk/emulator"]
    }

    /// Look on this Mac. `selectedDeveloper` is what `xcode-select -p` prints (asked only when DEVELOPER_DIR isn't set).
    public static func find(environment: [String: String] = ProcessInfo.processInfo.environment,
                            home: String = NSHomeDirectory(),
                            selectedDeveloper: () -> String? = { DeviceToolbox.selectedDeveloperFolder() },
                            isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> DeviceToolbox {
        var box = DeviceToolbox()
        // /usr/bin/xcrun is on every Mac (a stand-in that offers to install the command line tools), so it proves
        // nothing: simctl in the developer folder in use is what counts. The command line tools alone have none.
        if isExecutable("/usr/bin/xcrun") {
            let set = (environment["DEVELOPER_DIR"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let chosen: String? = set.isEmpty ? selectedDeveloper() : set
            if var folder = chosen {
                while folder.count > 1, folder.hasSuffix("/") { folder.removeLast() }
                for candidate in [folder, folder + "/Contents/Developer"] where isExecutable(candidate + "/usr/bin/simctl") {
                    box.xcrun = "/usr/bin/xcrun"
                    box.developer = candidate
                    break
                }
            }
        }
        for root in androidSDKCandidates(environment: environment, home: home) {
            let adb = root + "/platform-tools/adb"
            if isExecutable(adb) {
                box.adb = adb
                box.androidSDK = root
                let emulator = root + "/emulator/emulator"
                box.emulator = isExecutable(emulator) ? emulator : nil
                break
            }
        }
        let path = searchPath(environment: environment, home: home)
        if box.adb == nil { box.adb = firstExecutable("adb", in: path, isExecutable: isExecutable) }
        if box.emulator == nil { box.emulator = firstExecutable("emulator", in: path, isExecutable: isExecutable) }
        box.idb = firstExecutable("idb", in: path, isExecutable: isExecutable)
        box.axe = firstExecutable("axe", in: path, isExecutable: isExecutable)
        return box
    }

    /// The developer folder `xcode-select -p` names, or nil (no Xcode or command line tools selected).
    public static func selectedDeveloperFolder() -> String? {
        let result = DeviceProcess.runBlocking("/usr/bin/xcode-select", ["-p"], timeout: 10, input: nil)
        guard result.ok else { return nil }
        let path = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.hasPrefix("/") ? path : nil
    }

    /// Where an Android SDK may be, in the order they are tried.
    static func androidSDKCandidates(environment: [String: String], home: String) -> [String] {
        var list: [String] = []
        for raw in [environment["ANDROID_HOME"], environment["ANDROID_SDK_ROOT"], home + "/Library/Android/sdk"] {
            guard var path = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { continue }
            if path.hasPrefix("~/") { path = home + String(path.dropFirst()) }
            while path.count > 1, path.hasSuffix("/") { path.removeLast() }
            if !list.contains(path) { list.append(path) }
        }
        return list
    }

    /// PATH's folders, then the extra ones.
    static func searchPath(environment: [String: String], home: String) -> [String] {
        var folders: [String] = []
        for raw in (environment["PATH"] ?? "").split(separator: ":", omittingEmptySubsequences: true) {
            let folder = String(raw)
            if !folders.contains(folder) { folders.append(folder) }
        }
        for extra in extraDirectories(home: home) where !folders.contains(extra) {
            folders.append(extra)
        }
        return folders
    }

    static func firstExecutable(_ name: String, in folders: [String], isExecutable: (String) -> Bool) -> String? {
        for folder in folders {
            let candidate = (folder.hasSuffix("/") ? folder : folder + "/") + name
            if isExecutable(candidate) { return candidate }
        }
        return nil
    }

    /// One line per platform for device_list: what is there and what is missing.
    public var summary: String {
        var lines: [String] = []
        if xcrun == nil {
            lines.append("iOS: Xcode's simctl isn't there — install Xcode, open it once, and select it (`sudo xcode-select -s /Applications/Xcode.app`) for the iOS Simulator.")
        } else {
            let helper = idb != nil ? "idb (taps, typing and the UI tree without the mouse)"
                : axe != nil ? "AXe (taps, typing and the UI tree without the mouse)"
                : "no idb or AXe: taps and typing go to the Simulator window with the mouse, and device_ui reads only what that window shows — `brew install cameroncooke/axe/axe` does both properly"
            lines.append("iOS: Xcode's simctl; \(helper).")
        }
        if let adb {
            if let emulator {
                lines.append("Android: adb at \(adb); emulator at \(emulator).")
            } else {
                lines.append("Android: adb at \(adb); no emulator program (install the Android Emulator in Android Studio's SDK Manager).")
            }
        } else {
            lines.append("Android: no adb — install Android Studio (or `brew install android-platform-tools`), or set ANDROID_HOME.")
        }
        return lines.joined(separator: "\n")
    }
}
