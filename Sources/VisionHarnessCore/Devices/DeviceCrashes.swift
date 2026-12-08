import Foundation

// MARK: - Crashes: found in what the devices leave behind, said first and plainly

/// One crash of an app on a device.
public struct DeviceCrash: Sendable, Equatable {
    /// The app: its bundle id or package when known, else its process name.
    public var app: String
    /// When it happened, as the report says it.
    public var time: String
    /// "EXC_BAD_ACCESS (SIGSEGV)", "java.lang.NullPointerException: …", "Fatal signal 11 (SIGSEGV)"…
    public var reason: String
    /// The first lines of the stack (the app's own frames are what to read).
    public var stack: [String]
    /// The report on disk (iOS), to read in full.
    public var file: String?

    public init(app: String, time: String, reason: String, stack: [String] = [], file: String? = nil) {
        self.app = app
        self.time = time
        self.reason = reason
        self.stack = stack
        self.file = file
    }

    /// The block device_logs and device_launch lead with.
    public var report: String {
        var lines = ["CRASH: \(app) at \(time) — \(reason)"]
        lines += stack.prefix(12).map { "    " + $0 }
        if let file { lines.append("    (full report: \(file))") }
        return lines.joined(separator: "\n")
    }
}

public enum DeviceCrashes {

    // MARK: iOS: the .ips reports macOS writes for simulator apps

    /// Read one crash report (`~/Library/Logs/DiagnosticReports/*.ips`): a JSON header line, then the JSON body. Nil
    /// for anything that isn't an app crash (hangs, resource reports), or for a report from another simulator when
    /// `udid` is given.
    public static func ips(_ text: String, file: String? = nil, udid: String? = nil) -> DeviceCrash? {
        // A report still being written doesn't end its JSON yet: it is read on a later look.
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("}") else { return nil }
        guard let newline = text.firstIndex(of: "\n") else { return nil }
        let headerText = String(text[..<newline])
        let bodyText = String(text[text.index(after: newline)...])
        guard let header = try? JSONSerialization.jsonObject(with: Data(headerText.utf8)) as? [String: Any] else { return nil }
        // 309: a crash (the modern format); 109: the older crash format.
        let bugType = (header["bug_type"] as? String) ?? (header["bug_type"] as? NSNumber)?.stringValue ?? ""
        guard bugType == "309" || bugType == "109" else { return nil }
        let body = (try? JSONSerialization.jsonObject(with: Data(bodyText.utf8))) as? [String: Any] ?? [:]
        if let udid {
            // The simulator's coalition names it; else the app's path does (in any case: ids are written both ways).
            let id = udid.lowercased()
            let coalition = (body["coalitionName"] as? String ?? "").lowercased()
            let path = (body["procPath"] as? String ?? "").lowercased()
            guard coalition == "com.apple.coresimulator.simdevice.\(id)" || path.contains("/coresimulator/devices/\(id)/") else {
                return nil
            }
        }
        let bundle = (header["bundleID"] as? String)
            ?? ((body["bundleInfo"] as? [String: Any])?["CFBundleIdentifier"] as? String)
        let app = bundle ?? (header["app_name"] as? String) ?? (body["procName"] as? String) ?? "an app"
        let time = (body["captureTime"] as? String) ?? (header["timestamp"] as? String) ?? "?"

        var reason = "crashed"
        if let exception = body["exception"] as? [String: Any] {
            let type = exception["type"] as? String ?? ""
            let signal = exception["signal"] as? String ?? ""
            reason = signal.isEmpty ? type : "\(type) (\(signal))"
            if let subtype = exception["subtype"] as? String, !subtype.isEmpty { reason += " " + subtype }
        }
        // What the runtime said as it went down ("Fatal error: Index out of range", "abort() called", an uncaught
        // NSException's reason) — usually the most useful line.
        var messages: [String] = []
        if let asi = body["asi"] as? [String: Any] {
            for (_, value) in asi.sorted(by: { $0.key < $1.key }) {
                for line in value as? [String] ?? [] where !messages.contains(line) { messages.append(line) }
            }
        }
        if let termination = body["termination"] as? [String: Any],
           let indicator = termination["indicator"] as? String, !indicator.isEmpty, messages.isEmpty {
            messages.append(indicator)
        }
        if !messages.isEmpty { reason += ": " + messages.prefix(3).joined(separator: " · ") }

        // The stack: the exception's backtrace when there is one (it is where an uncaught exception was thrown),
        // else the thread that crashed.
        let images = (body["usedImages"] as? [[String: Any]] ?? []).map { $0["name"] as? String ?? "?" }
        func frames(_ list: [[String: Any]]) -> [String] {
            list.prefix(16).map { frame in
                let image = (frame["imageIndex"] as? Int).flatMap { $0 >= 0 && $0 < images.count ? images[$0] : nil } ?? "?"
                let symbol = frame["symbol"] as? String ?? "???"
                var line = "\(image)  \(symbol)"
                if let file = frame["sourceFile"] as? String {
                    line += " (\(file)" + ((frame["sourceLine"] as? Int).map { ":\($0)" } ?? "") + ")"
                }
                return line
            }
        }
        var stack: [String] = []
        if let backtrace = body["lastExceptionBacktrace"] as? [[String: Any]], !backtrace.isEmpty {
            stack = frames(backtrace)
        } else if let threads = body["threads"] as? [[String: Any]] {
            let faulting = body["faultingThread"] as? Int
            let crashed = threads.first { ($0["triggered"] as? Bool) == true }
                ?? faulting.flatMap { $0 >= 0 && $0 < threads.count ? threads[$0] : nil }
            if let crashed, let list = crashed["frames"] as? [[String: Any]] { stack = frames(list) }
        }
        return DeviceCrash(app: app, time: time, reason: reason, stack: stack, file: file)
    }

    // MARK: Android: logcat's crash buffer (and ANRs from the main buffer)

    /// The crashes in `logcat -b crash` (and "ANR in" lines from the main buffer): Java/Kotlin exceptions
    /// ("FATAL EXCEPTION"), native crashes ("Fatal signal"), and apps not responding. With `package`, only that app's.
    public static func logcat(_ text: String, package: String? = nil) -> [DeviceCrash] {
        var crashes: [DeviceCrash] = []
        var current: DeviceCrash?
        var collecting = false

        func finish() {
            if let crash = current, belongs(crash.app, to: package) {
                crashes.append(crash)
            }
            current = nil
            collecting = false
        }

        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let (time, tag, message) = splitLogcat(line)
            if message.hasPrefix("FATAL EXCEPTION") {
                finish()
                current = DeviceCrash(app: "?", time: time, reason: "")
                collecting = true
                continue
            }
            if collecting, tag == "AndroidRuntime" {
                if message.hasPrefix("Process:") {
                    // "Process: com.example.app, PID: 1234"
                    let name = message.dropFirst("Process:".count).split(separator: ",").first
                    current?.app = name.map { $0.trimmingCharacters(in: .whitespaces) } ?? "?"
                } else if current?.reason.isEmpty == true {
                    current?.reason = message.trimmingCharacters(in: .whitespaces)
                } else if (current?.stack.count ?? 0) < 24 {
                    current?.stack.append(message.trimmingCharacters(in: .whitespaces))
                }
                continue
            }
            if message.hasPrefix("Fatal signal") {
                finish()
                // "Fatal signal 11 (SIGSEGV), code 1 (SEGV_MAPERR), fault addr 0x0 in tid 1234 (RenderThread), pid 1234 (com.example.app)"
                var app = "?"
                if let pidRange = message.range(of: "pid ", options: .backwards),
                   let open = message[pidRange.upperBound...].firstIndex(of: "("),
                   let close = message[open...].firstIndex(of: ")") {
                    app = String(message[message.index(after: open)..<close])
                }
                current = DeviceCrash(app: app, time: time, reason: message)
                finish()
                continue
            }
            if message.hasPrefix("ANR in ") {
                finish()
                // "ANR in com.example.app (com.example.app/.MainActivity)"
                let rest = message.dropFirst("ANR in ".count)
                let app = rest.split(separator: " ").first.map(String.init) ?? "?"
                current = DeviceCrash(app: app, time: time, reason: "the app stopped responding (ANR)")
                finish()
                continue
            }
            if collecting, tag != "AndroidRuntime" { finish() }
        }
        finish()
        return crashes
    }

    /// Whether a crash's app is `package` (any app when it is nil): the same name, one of its processes
    /// ("com.example.app:sync"), or the short name a native crash gives — the kernel keeps 15 characters of a process
    /// name, and Android keeps the end of a long one ("com.example.myapp" shows as "m.example.myap").
    static func belongs(_ app: String, to package: String?) -> Bool {
        guard let package, !package.isEmpty else { return true }
        if app == package || app.hasPrefix(package + ":") { return true }
        return app.count >= 12 && app.count <= 15 && package.count > app.count && package.contains(app)
    }

    /// A threadtime logcat line ("05-01 10:11:12.345  1234  1234 E AndroidRuntime: message") as its time, tag and
    /// message. Lines in other formats come back whole as the message.
    static func splitLogcat(_ line: String) -> (time: String, tag: String, message: String) {
        let words = line.split(separator: " ", omittingEmptySubsequences: true)
        // date time pid tid level tag: message
        guard words.count >= 6, words[0].contains("-"), words[1].contains(":"),
              let colon = line.range(of: ": ") else { return ("", "", line) }
        let time = "\(words[0]) \(words[1])"
        let beforeColon = line[..<colon.lowerBound].split(separator: " ", omittingEmptySubsequences: true)
        let tag = beforeColon.count >= 6 ? beforeColon[5...].joined(separator: " ") : ""
        return (time, tag, String(line[colon.upperBound...]))
    }

    // MARK: Log levels

    /// logcat's priority letter for a level the agent names ("error", "warn", "info", "debug", "verbose").
    public static func logcatPriority(_ level: String?) -> String {
        switch level?.lowercased() {
        case "verbose", "v", "all": return "V"
        case "debug", "d": return "D"
        case "info", "i": return "I"
        case "warn", "warning", "w": return "W"
        case "error", "e": return "E"
        case "fatal", "f": return "F"
        default: return "I"
        }
    }

    /// The `log show` arguments for the simulator's unified log: its level flags and the predicate (the app's process
    /// or its subsystem; errors and faults only at "error").
    public static func iosLogArguments(executable: String?, bundleID: String?, level: String?, minutes: Int) -> [String] {
        var args = ["log", "show", "--style", "compact", "--last", "\(max(1, minutes))m"]
        let lowered = level?.lowercased() ?? ""
        if ["debug", "verbose", "all", "d", "v"].contains(lowered) { args += ["--info", "--debug"] }
        else if ["info", "i"].contains(lowered) { args += ["--info"] }
        var clauses: [String] = []
        if let executable, !executable.isEmpty { clauses.append("process == \"\(escapePredicate(executable))\"") }
        if let bundleID, !bundleID.isEmpty { clauses.append("subsystem == \"\(escapePredicate(bundleID))\"") }
        var predicate = clauses.joined(separator: " OR ")
        if ["error", "e", "fatal", "f", "fault"].contains(lowered) {
            let levels = "(messageType == error OR messageType == fault)"
            predicate = predicate.isEmpty ? levels : "(\(predicate)) AND \(levels)"
        }
        if !predicate.isEmpty { args += ["--predicate", predicate] }
        return args
    }

    static func escapePredicate(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
