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

    public static let run: DeviceCommandRunner = { program, arguments, timeout, input in
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runBlocking(program, arguments, timeout: timeout, input: input))
            }
        }
    }

    public static let launch: DeviceLauncher = { program, arguments, log in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.environment = environment()
        process.standardInput = FileHandle.nullDevice
        FileManager.default.createFile(atPath: log.path, contents: nil)
        if let handle = try? FileHandle(forWritingTo: log) {
            process.standardOutput = handle
            process.standardError = handle
        } else {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        do {
            try process.run()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// This app's environment with the folders where Homebrew, pip and the Android SDK put their programs on PATH (an
    /// app opened from the Finder gets only /usr/bin:/bin:/usr/sbin:/sbin, and idb needs to find idb_companion).
    static func environment(base: [String: String] = ProcessInfo.processInfo.environment,
                            home: String = NSHomeDirectory()) -> [String: String] {
        var env = base
        var directories = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            .split(separator: ":", omittingEmptySubsequences: true).map(String.init)
        for extra in DeviceToolbox.extraDirectories(home: home) where !directories.contains(extra) {
            directories.append(extra)
        }
        env["PATH"] = directories.joined(separator: ":")
        if (env["HOME"] ?? "").isEmpty { env["HOME"] = home }
        return env
    }

    /// Output gathered from both pipes as it arrives (reading as it comes keeps a large screenshot from filling the
    /// pipe and stalling the program).
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data()
        private var err = Data()
        private var outOpen = true
        private var errOpen = true

        func add(_ chunk: Data, error: Bool) {
            lock.lock(); defer { lock.unlock() }
            if error {
                if err.count < 1_000_000 { err.append(chunk) }
            } else if out.count < DeviceProcess.maxOutput {
                out.append(chunk)
            }
        }

        func close(error: Bool) {
            lock.lock(); defer { lock.unlock() }
            if error { errOpen = false } else { outOpen = false }
        }

        var bothClosed: Bool {
            lock.lock(); defer { lock.unlock() }
            return !outOpen && !errOpen
        }

        var result: (Data, Data) {
            lock.lock(); defer { lock.unlock() }
            return (out, err)
        }
    }

    static func runBlocking(_ program: String, _ arguments: [String], timeout: TimeInterval,
                            input: Data?) -> DeviceCommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.environment = environment()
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
        let collector = Collector()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                collector.close(error: false)
            } else {
                collector.add(chunk, error: false)
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                collector.close(error: true)
            } else {
                collector.add(chunk, error: true)
            }
        }
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return DeviceCommandResult(status: -1, error: "\(URL(fileURLWithPath: program).lastPathComponent) didn't start: \(error.localizedDescription)")
        }
        if let inPipe, let input {
            // Small inputs only (text for the pasteboard). A program that exited before reading must fail the write
            // with EPIPE, not kill the app with SIGPIPE.
            let fd = inPipe.fileHandleForWriting.fileDescriptor
            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
            input.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                    if written > 0 { offset += written; continue }
                    if written < 0 && errno == EINTR { continue }
                    break
                }
            }
            try? inPipe.fileHandleForWriting.close()
        }
        var timedOut = false
        if finished.wait(timeout: .now() + max(1, timeout)) == .timedOut {
            timedOut = true
            process.terminate()
            if finished.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 2)
            }
        }
        // The rest of the output: a moment for the pipes to reach their end. A daemon the program started (adb's
        // server) can keep them open for good, so this doesn't wait for that.
        let deadline = Date().addingTimeInterval(0.5)
        while !collector.bothClosed && Date() < deadline { usleep(10_000) }
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        let (out, err) = collector.result
        return DeviceCommandResult(status: timedOut ? -1 : process.terminationStatus, output: out,
                                   error: String(decoding: err, as: UTF8.self), timedOut: timedOut)
    }
}

// MARK: - Where the programs are

/// The programs the device tools use, found once. iOS: `xcrun` (simctl comes with Xcode) and, when installed, idb or
/// AXe, which tap and read the screen without moving the mouse. Android: adb and the emulator from the SDK
/// (ANDROID_HOME, ANDROID_SDK_ROOT, or where Android Studio puts it: ~/Library/Android/sdk), or an adb on PATH.
public struct DeviceToolbox: Sendable, Equatable {
    public var xcrun: String?
    public var adb: String?
    public var emulator: String?
    public var idb: String?
    public var axe: String?
    /// The Android SDK the adb came from (nil for an adb found on PATH).
    public var androidSDK: String?

    public init(xcrun: String? = nil, adb: String? = nil, emulator: String? = nil, idb: String? = nil,
                axe: String? = nil, androidSDK: String? = nil) {
        self.xcrun = xcrun
        self.adb = adb
        self.emulator = emulator
        self.idb = idb
        self.axe = axe
        self.androidSDK = androidSDK
    }

    /// Folders a GUI app doesn't have on PATH but developer tools live in.
    static func extraDirectories(home: String) -> [String] {
        ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin",
         home + "/Library/Android/sdk/platform-tools", home + "/Library/Android/sdk/emulator"]
    }

    /// Look on this Mac.
    public static func find(environment: [String: String] = ProcessInfo.processInfo.environment,
                            home: String = NSHomeDirectory(),
                            isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> DeviceToolbox {
        var box = DeviceToolbox()
        box.xcrun = isExecutable("/usr/bin/xcrun") ? "/usr/bin/xcrun" : nil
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
            lines.append("iOS: xcrun isn't there — install Xcode (and run it once) for the iOS Simulator.")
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
