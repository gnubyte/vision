import Foundation
import Darwin

// MARK: - Background processes (interact with long-running programs)
//
// `run_shell_command` is one-shot: it captures output, waits, and kills
// anything still talking to a prompt. That is the right shape for builds and
// greps, but wrong for a game engine, a dev server, a REPL, or an installer
// that waits for a yes/no. These tools keep a process alive on its own pty
// between tool calls: `process_start` launches it, `process_read` streams
// whatever it printed since the last read (with an `until` match so the model
// can wait for "Godot Engine v" or "SCRIPT ERROR" instead of polling blindly),
// `process_write` types into it, `process_stop` ends it.
//
// The output buffer is a bounded ring; each reader holds its own cursor, so a
// model turn that reads twice never sees the same bytes twice, and a crashed
// process still reports its exit code.

/// One live (or recently exited) background process.
public final class BackgroundProcess: @unchecked Sendable {
    public let id: String
    public let command: String
    /// The chat that started it (the root chat: a subagent's processes belong to its parent's chat). Only that
    /// chat's tools see it, and deleting or archiving the chat stops it. Nil outside a chat.
    public let owner: String?
    public let startedAt = Date()
    private(set) var pid: pid_t = -1

    private let lock = NSLock()
    private let pty: PTY
    /// Raw pty bytes, trimmed to the last `ringLimit`.
    private var buffer = Data()
    private var ringLimit = 512_000
    private var dropped = 0            // bytes trimmed from the front of buffer
    private var exited: Int32?         // nil while running
    private var exitedAt: Date?
    /// The signal a stop began with; 0 when no stop has begun. See `stop(kill:)`.
    private var stopSignal: Int32 = 0
    /// Per-reader cursors: how far into `buffer` each reader position has seen.
    /// Cursors are absolute (buffer offset + dropped).
    private var cursors: [String: Int] = [:]
    /// Total bytes ever appended (absolute end offset).
    private var written = 0

    init(id: String, command: String, owner: String? = nil) {
        self.id = id
        self.command = command
        self.owner = owner
        self.pty = PTY()
    }

    /// Launch on a fresh pty. `cols`/`rows` size the TTY (TUIs redraw to fit). The handlers go in with the
    /// start, so a command that fails at once still has its output and exit status recorded.
    func start(cwd: URL, environment: [String: String], cols: UInt16, rows: UInt16) -> Bool {
        let ok = pty.start(shell: "/bin/bash", arguments: ["-c", command], cwd: cwd,
                           cols: cols, rows: rows, environment: environment,
                           onOutput: { [weak self] chunk in self?.append(chunk) },
                           onExit: { [weak self] status in self?.recordExit(status) })
        if ok { pid = pty.pid }
        return ok
    }

    private func recordExit(_ status: Int32) {
        let stopping: Int32 = lock.withLock {
            exited = status
            exitedAt = Date()
            return stopSignal
        }
        // Stopped, and bash has gone: its session once more, for a child it was starting as the first signal
        // landed (see `stop(kill:)`).
        if stopping != 0 { PTY.signalSession(pid, stopping) }
    }

    private func append(_ chunk: Data) {
        lock.withLock {
            buffer.append(chunk)
            written += chunk.count
            if buffer.count > ringLimit {
                let cut = buffer.count - ringLimit
                buffer.removeFirst(cut)
                dropped += cut
            }
        }
    }

    // Whether it runs is what its exit says, not the pty: the pty is closed by a stop well before the program
    // is gone, and asking the pty under this lock would wait on its queue while that queue waits on this lock.
    var isRunning: Bool { lock.withLock { exited == nil } }

    var exitStatus: Int32? { lock.withLock { exited } }

    /// When it exited, if it has.
    var exitDate: Date? { lock.withLock { exitedAt } }

    func write(_ text: String) {
        pty.write(text)
    }

    func resize(cols: UInt16, rows: UInt16) { pty.resize(cols: cols, rows: rows) }

    /// TERM (then KILL 1.5 s later to whatever is still there), or KILL at once, to everything in the pty's
    /// session: bash leads it (forkpty), and what bash starts stays in it, in bash's process group or one of its
    /// own (`PTY.signalSession`). A process that exited before the stop is not signalled at all.
    ///
    /// Bash going doesn't end the stop: what it started may not have gone with it. A child that ignores SIGTERM
    /// and SIGHUP (a server shutting down in its own time, a `nohup`) outlives bash, and so does one bash was
    /// forking as the signal landed, which came into being after the session was signalled and never got it.
    /// So the session gets the stop's signal again when bash exits, and the SIGKILL goes to it whether or not
    /// bash is still there. Safe after bash has been reaped: a session's id stays its own while anyone is left
    /// in it.
    func stop(kill: Bool) {
        if pid > 0, isRunning {
            let signal = kill ? SIGKILL : SIGTERM
            lock.withLock { stopSignal = signal }
            PTY.signalSession(pid, signal)
            if !kill {
                // Give handlers a beat, then make it final. Held strongly: a process dropped from the registry
                // in the meantime must still get its SIGKILL.
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { [self] in
                    PTY.signalSession(pid, SIGKILL)
                }
            }
        }
        pty.terminate()
    }

    /// Bytes a reader has not seen yet, advancing its cursor. `reader` is the
    /// tool-call id, so each call reads the stream exactly once. An unknown
    /// reader starts from "everything available now" if `fromEnd`, else from
    /// the oldest retained byte.
    func drain(reader: String, fromEnd: Bool = false) -> (text: String, status: Int32?, running: Bool) {
        lock.withLock {
            let end = dropped + buffer.count
            let start: Int
            if let cursor = cursors[reader] {
                start = min(max(cursor, dropped), end)
            } else {
                start = fromEnd ? end : dropped
            }
            cursors[reader] = end
            let skip = start - dropped
            let slice = buffer.dropFirst(skip)
            return (String(decoding: Data(slice), as: UTF8.self), exited, exited == nil)
        }
    }

    /// Whether output arrived since an absolute offset (for `until` polling).
    func tailSince(_ offset: Int) -> (text: String, end: Int, running: Bool) {
        lock.withLock {
            let end = dropped + buffer.count
            let start = min(max(offset, dropped), end)
            let slice = buffer.dropFirst(start - dropped)
            return (String(decoding: Data(slice), as: UTF8.self), end, exited == nil)
        }
    }

    /// Everything retained, without touching any cursor (`all: true`).
    func peekAll() -> String {
        lock.withLock { String(decoding: buffer, as: UTF8.self) }
    }

    /// Advance a reader's cursor without returning bytes (an `until` wait
    /// already reported what it saw; a later plain read must not repeat it).
    func consume(reader: String, to offset: Int) {
        lock.withLock {
            let end = dropped + buffer.count
            cursors[reader] = max(cursors[reader] ?? 0, min(offset, end))
        }
    }

    /// Absolute end offset right now (before a first read, use it to skip noise).
    var endOffset: Int { lock.withLock { dropped + buffer.count } }

    /// Where a reader's cursor currently sits (absolute), if it has read before.
    /// The `until` poll starts here so bytes printed *before* the call are not
    /// skipped and then silently consumed.
    func cursor(_ reader: String) -> Int? { lock.withLock { cursors[reader] } }

    func summaryLine() -> String {
        let age = Int(Date().timeIntervalSince(startedAt))
        if let status = exitStatus {
            let ago = Int(Date().timeIntervalSince(exitDate ?? startedAt))
            return "\(id)  exited(\(status))  \(ago)s ago  \(command.prefix(90))"
        }
        return "\(id)  running(pid \(pid))  \(age)s  \(command.prefix(90))"
    }
}

extension NSLock {
    fileprivate func withLock<T>(_ body: () -> T) -> T {
        lock(); defer { unlock() }; return body()
    }
}

// MARK: - The registry of live processes

/// Shared across engines and subagents: a process started by the main agent is readable by a subagent, and
/// survives engine rebuilds between turns. Each process belongs to the chat that started it (`owner`): the tools
/// see only their own chat's, and the app stops a chat's processes when the chat is deleted, archived, or a queue
/// task's run in it ends. Stop in the chat leaves them running on purpose — a dev server the user asked for keeps
/// serving.
public final class ProcessManager: @unchecked Sendable {
    public static let shared = ProcessManager()

    /// Why `startProcess` didn't start anything.
    public enum StartError: Error, Equatable {
        /// The chat already has this many processes running.
        case chatLimit(Int)
        /// The app as a whole has this many running.
        case appLimit(Int)
        /// forkpty failed (out of ptys or descriptors).
        case launchFailed
    }

    private let lock = NSLock()
    private var processes: [String: BackgroundProcess] = [:]
    private var nextID = 1
    /// Starts under way, counted against the limits before their process is registered.
    private var pending: [String: Int] = [:]
    private var pendingTotal = 0
    /// Exited processes stay listed (readable) for this long after they exit, then are dropped.
    private let retention: TimeInterval
    /// The most processes one chat may have running at once, and the whole app. Each one holds a pty, a few
    /// descriptors, a 512 KB output ring and whatever the program itself uses; past these, a model that keeps
    /// starting servers without stopping the old ones gets told so instead of piling them up.
    public let perOwnerLimit: Int
    public let globalLimit: Int
    /// The most exited processes one chat keeps listed (newest first), whatever their age. A chat that runs a test
    /// or a build with process_start every minute would otherwise keep thirty of them, each with its output, and
    /// twenty such chats hundreds (the soak test's PTY run listed two thousand after ten minutes).
    public let exitedPerOwner: Int

    public init(perOwnerLimit: Int = 8, globalLimit: Int = 40, retention: TimeInterval = 30 * 60,
                exitedPerOwner: Int = 20) {
        self.perOwnerLimit = perOwnerLimit
        self.globalLimit = globalLimit
        self.retention = retention
        self.exitedPerOwner = exitedPerOwner
    }

    private static func key(_ owner: String?) -> String { owner ?? "" }

    /// Start `command` for `owner`, within the limits.
    public func startProcess(command: String, cwd: URL, environment: [String: String] = [:],
                             cols: UInt16 = 160, rows: UInt16 = 50,
                             owner: String? = nil) -> Result<BackgroundProcess, StartError> {
        let slot = Self.key(owner)
        let reserved: Result<String, StartError> = lock.withLock {
            pruneLocked()
            let live = processes.values.filter { $0.isRunning }
            if live.count + pendingTotal >= globalLimit { return .failure(.appLimit(globalLimit)) }
            let mine = live.filter { Self.key($0.owner) == slot }.count + pending[slot, default: 0]
            if mine >= perOwnerLimit { return .failure(.chatLimit(perOwnerLimit)) }
            pending[slot, default: 0] += 1
            pendingTotal += 1
            let newID = "p\(nextID)"
            nextID += 1
            return .success(newID)
        }
        guard case .success(let id) = reserved else {
            if case .failure(let error) = reserved { return .failure(error) }
            return .failure(.launchFailed)
        }
        let process = BackgroundProcess(id: id, command: command, owner: owner)
        let ok = process.start(cwd: cwd, environment: environment, cols: cols, rows: rows)
        lock.withLock {
            pending[slot, default: 1] -= 1
            if pending[slot] == 0 { pending[slot] = nil }
            pendingTotal -= 1
            if ok { processes[id] = process }
        }
        return ok ? .success(process) : .failure(.launchFailed)
    }

    /// Start `command` with no owner; nil when it could not start (a limit, or forkpty failed).
    public func start(command: String, cwd: URL, environment: [String: String] = [:],
                      cols: UInt16 = 160, rows: UInt16 = 50, owner: String? = nil) -> BackgroundProcess? {
        try? startProcess(command: command, cwd: cwd, environment: environment,
                          cols: cols, rows: rows, owner: owner).get()
    }

    /// Any process by id, whoever owns it.
    public func get(_ id: String) -> BackgroundProcess? {
        lock.withLock { processes[id] }
    }

    /// The process with this id when `owner` owns it. Another chat's id reads as unknown.
    public func get(_ id: String, owner: String?) -> BackgroundProcess? {
        lock.withLock {
            guard let process = processes[id], Self.key(process.owner) == Self.key(owner) else { return nil }
            return process
        }
    }

    /// Every process, oldest first.
    public func all() -> [BackgroundProcess] {
        lock.withLock {
            pruneLocked()
            return processes.values.sorted { $0.startedAt < $1.startedAt }
        }
    }

    /// `owner`'s processes, oldest first.
    public func all(owner: String?) -> [BackgroundProcess] {
        all().filter { Self.key($0.owner) == Self.key(owner) }
    }

    /// Stop one of `owner`'s processes; false when it has none by that id.
    public func stop(_ id: String, kill: Bool, owner: String?) -> Bool {
        guard let process = get(id, owner: owner) else { return false }
        process.stop(kill: kill)
        return true
    }

    public func stop(_ id: String, kill: Bool) -> Bool {
        guard let process = get(id) else { return false }
        process.stop(kill: kill)
        return true
    }

    /// Everything, at once (the app is quitting).
    public func stopAll() {
        for process in all() { process.stop(kill: true) }
    }

    /// Everything `owner` started: TERM, then KILL after a beat for what ignores it. They leave the registry
    /// too — the chat they belonged to is gone or done, and nothing will read them again. Returns how many
    /// were still running.
    @discardableResult
    public func stopAll(owner: String) -> Int {
        let mine: [BackgroundProcess] = lock.withLock {
            let owned = processes.values.filter { $0.owner == owner }
            for process in owned { processes.removeValue(forKey: process.id) }
            return owned
        }
        var running = 0
        for process in mine {
            if process.isRunning { running += 1 }
            process.stop(kill: false)
        }
        return running
    }

    /// Drops processes that exited more than `retention` ago (measured from the exit, so a long-running server
    /// that just crashed stays readable for the whole window). Their pty is closed when the last reference goes.
    private func pruneLocked() {
        let now = Date()
        var exited: [String: [(id: String, at: Date)]] = [:]
        for (id, process) in processes {
            guard let exitedAt = process.exitDate else { continue }
            if now.timeIntervalSince(exitedAt) > retention {
                processes.removeValue(forKey: id)
            } else {
                exited[Self.key(process.owner), default: []].append((id, exitedAt))
            }
        }
        // Past each chat's allowance, the ones that exited longest ago go first.
        for (_, list) in exited where list.count > exitedPerOwner {
            for old in list.sorted(by: { $0.at > $1.at }).dropFirst(exitedPerOwner) {
                processes.removeValue(forKey: old.id)
            }
        }
    }
}

// MARK: - Output hygiene

/// Terminal noise removal for text headed to the model: strip CSI/OSC/Osc
/// sequences and C0 controls except newline/tab. Cheap regex-free scanner —
/// this runs on every read of a chatty process.
public enum PTYText {
    public static func clean(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        var iterator = raw.utf16.makeIterator()
        while let unit = iterator.next() {
            switch unit {
            case 0x1B: // ESC
                skipEscape(&iterator)
            case 0x07, 0x08: // bell, backspace
                break
            case 0x0D: // CR: keep raw — a line full of CRs is a spinner, collapsed below
                out.append("\r")
            case 0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F:
                break
            default:
                if let scalar = Unicode.Scalar(unit) { out.append(Character(scalar)) }
                // Surrogate pair: combine with the next unit.
                if (0xD800...0xDBFF).contains(unit), let low = iterator.next() {
                    let combined = (UInt32(unit - 0xD800) << 10) + UInt32(low - 0xDC00) + 0x10000
                    if let scalar = Unicode.Scalar(combined) { out.append(Character(scalar)) }
                }
            }
        }
        // Collapse progress-bar spam: many \r-split fragments per line.
        // A terminal ends its lines with CR LF, and to Swift that pair is one Character — equal to neither "\n" nor
        // "\r". Splitting by Character therefore never split such output into lines at all, and one stray CR
        // anywhere in it was then taken for a spinner: everything before it was thrown away. So the line ends
        // become plain LF first (in a loop: "\r\r\n" leaves a new pair behind), and the text is cut literally.
        var normalized = out
        while normalized.contains("\r\n") {
            normalized = normalized.replacingOccurrences(of: "\r\n", with: "\n")
        }
        var lines = normalized.components(separatedBy: "\n")
        lines = lines.map { line in
            // Keep only the last fragment of CR-overwritten lines (spinners).
            guard line.contains("\r") else { return line }
            return line.components(separatedBy: "\r").last { !$0.isEmpty } ?? ""
        }
        // Collapse >2 blank runs.
        var collapsed: [String] = []
        var blanks = 0
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                blanks += 1
                if blanks > 2 { continue }
            } else {
                blanks = 0
            }
            collapsed.append(line)
        }
        return collapsed.joined(separator: "\n")
    }

    private static func skipEscape(_ iterator: inout String.UTF16View.Iterator) {
        guard let first = iterator.next() else { return }
        switch first {
        case 0x5B: // '[' — CSI: consume until a final byte @..~
            while let unit = iterator.next() {
                if (0x40...0x7E).contains(unit) { return }
            }
        case 0x5D: // ']' — OSC: consume until BEL or ST (ESC \)
            var previous: UInt16 = 0
            while let unit = iterator.next() {
                if unit == 0x07 { return }
                if previous == 0x1B && unit == 0x5C { return }
                previous = unit
            }
        case 0x50, 0x58, 0x1B: // D-, X-, nested ESC: consume to ST
            var previous: UInt16 = 0
            while let unit = iterator.next() {
                if previous == 0x1B && unit == 0x5C { return }
                previous = unit
            }
        default:
            return // two-char escapes like ESC=, ESCc end here
        }
    }
}

// MARK: - Tools

public struct ProcessStartTool: ToolExecutor {
    public static let name = "process_start"
    public static let spec = ToolSpec(
        name: name,
        description: """
            Start a long-running process on its own pty and keep it alive between tool \
            calls — game engines, dev servers, REPLs, watchers, installers that ask \
            questions. Returns immediately with a process id; read its output with \
            process_read (which can wait for a line matching `until`), type into it with \
            process_write, end it with process_stop. Use this instead of run_shell_command \
            whenever the program must keep running while you work, or must respond to input.
            """,
        parameters: """
        {"type":"object","properties":{"command":{"type":"string","description":"The command to start"},"cwd":{"type":"string","description":"Working directory (default: project folder)"},"env":{"type":"object","additionalProperties":{"type":"string"},"description":"Extra environment variables"},"cols":{"type":"integer","description":"Terminal width (default 160)"},"rows":{"type":"integer","description":"Terminal height (default 50)"},"description":{"type":"string","description":"Short summary of what this process is for"}},"required":["command"]}
        """
    )

    public let manager: ProcessManager
    public init(manager: ProcessManager = .shared) { self.manager = manager }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        guard let command = Self.string(args, "command"), !command.isEmpty else {
            return .init(output: "Error: command is required.")
        }
        var environment: [String: String] = [:]
        if let env = JSONArgs.dictionary(args)["env"] as? [String: Any] {
            for (key, value) in env { environment[key] = "\(value)" }
        }
        let cwdRaw = Self.string(args, "cwd")
        let cwd = context.policy.resolve(cwdRaw ?? ".").url
        // It is a shell command like any other: not over a file another agent has, or a folder others are at work in.
        if let refusal = await context.refusal(running: command, in: cwd).refusal { return refusal }
        let cols = UInt16(clamping: min(400, max(20, Self.int(args, "cols", default: 160))))
        let rows = UInt16(clamping: min(200, max(8, Self.int(args, "rows", default: 50))))

        let owner = context.processOwner
        let process: BackgroundProcess
        switch manager.startProcess(command: command, cwd: cwd, environment: environment,
                                    cols: cols, rows: rows, owner: owner) {
        case .success(let started):
            process = started
        case .failure(.chatLimit(let limit)):
            return .init(output: "Error: this chat already has \(limit) background processes running, the most it may have. Stop one it no longer needs with process_stop (process_list shows them), then start this again.")
        case .failure(.appLimit(let limit)):
            return .init(output: "Error: \(limit) background processes are running across all chats, the most the app allows. Stop one this chat no longer needs with process_stop (process_list shows them), or try again later.")
        case .failure(.launchFailed):
            return .init(output: "Error: could not start the process (forkpty failed).")
        }
        // One shared "tool" cursor per chat for the agent loop: whatever a read (or this
        // first-output peek) reported is consumed, so no bytes are ever sent
        // to the model twice — the token budget for a chatty process stays
        // proportional to what it newly prints.
        let reader = ProcessReadTool.reader(for: context)
        try? await Task.sleep(nanoseconds: 700_000_000)
        let (text, status, running) = process.drain(reader: reader)
        let cleaned = PTYText.clean(text)
        var out = "Started \(process.id) (pid \(process.pid)): \(command)"
        if running {
            out += "\nStill running. Read output with process_read(id:\"\(process.id)\") — use `until` to wait for a specific line — and send input with process_write."
        } else if let status {
            out += "\nIt already exited with code \(status)."
        }
        if !cleaned.isEmpty {
            let head = String(cleaned.prefix(2000))
            out += "\nFirst output:\n\(head)"
        }
        return .init(output: out)
    }
}

public struct ProcessReadTool: ToolExecutor {
    public static let name = "process_read"
    public static let spec = ToolSpec(
        name: name,
        description: """
            Read everything a background process printed since your last read (per-call \
            cursor — you never see the same bytes twice). With `until`, poll for up to \
            `timeout` seconds until the new output contains that substring — the \
            efficient way to wait for "Godot Engine v", "ready to accept connections", \
            or a "SCRIPT ERROR" line instead of blindly re-reading. Reports exit status \
            when the process has ended.
            """,
        parameters: """
        {"type":"object","properties":{"id":{"type":"string","description":"Process id from process_start"},"until":{"type":"string","description":"Wait until the new output contains this text"},"timeout":{"type":"integer","description":"Max seconds to wait for `until` (default 20, max 120)"},"all":{"type":"boolean","description":"Also include output other readers already consumed"}},"required":["id"]}
        """
    )

    public let manager: ProcessManager
    public init(manager: ProcessManager = .shared) { self.manager = manager }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let owner = context.processOwner
        guard let id = Self.string(args, "id"),
              let process = manager.get(id, owner: owner) else {
            let listed = manager.all(owner: owner).map { "- \($0.summaryLine())" }.joined(separator: "\n")
            return .init(output: "Error: no such process\(listed.isEmpty ? "" : ". Live processes:\n\(listed)")")
        }
        let reader = Self.reader(for: context)

        if let until = Self.string(args, "until"), !until.isEmpty {
            let timeout = Double(min(120, max(1, Self.int(args, "timeout", default: 20))))
            let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1_000_000_000)
            var baseline = process.cursor(reader) ?? process.tailSince(process.endOffset).end
            var collected = ""
            var droppedEarlier = false
            // The end of what has been searched, so a match split across two reads is still found: each pass
            // cleans and searches only the new output plus this much of the old.
            var searchedTail = ""
            var stopped = false
            while DispatchTime.now().uptimeNanoseconds < deadline {
                let (chunk, end, running) = process.tailSince(baseline)
                baseline = end
                if !chunk.isEmpty {
                    collected += chunk
                    // Only the end is ever shown (capped at 16K), so a chatty process can't grow this without bound.
                    if collected.utf8.count > Self.outputCap * 4 {
                        collected = String(collected.suffix(Self.outputCap * 2))
                        droppedEarlier = true
                    }
                    let searched = searchedTail + PTYText.clean(chunk)
                    if searched.contains(until) {
                        process.consume(reader: reader, to: baseline)
                        return finish(process: process, id: id, raw: Self.marked(collected, droppedEarlier), matched: until)
                    }
                    searchedTail = String(searched.suffix(until.count))
                }
                if !running {
                    process.consume(reader: reader, to: baseline)
                    return finish(process: process, id: id, raw: Self.marked(collected, droppedEarlier), matched: nil)
                }
                // A cancelled task's sleep returns at once: without this the loop would spin flat out until the
                // deadline after Stop, and the chat would stay "stopping" with it.
                do { try await Task.sleep(nanoseconds: 250_000_000) } catch { stopped = true; break }
            }
            let cleaned = PTYText.clean(Self.marked(collected, droppedEarlier))
            process.consume(reader: reader, to: baseline)
            if stopped {
                return .init(output: """
                    Stopped waiting for "\(until)" from \(id).
                    Output seen while waiting:
                    \(Self.cap(cleaned))
                    """)
            }
            return .init(output: """
                No line matching "\(until)" within \(Int(timeout))s of \(id).
                Output seen while waiting:
                \(Self.cap(cleaned))
                \(process.isRunning ? "It is still running — keep waiting with a longer timeout, or check whether it is stuck at a prompt (process_write may unblock it)." : "The process has exited.")
                """)
        }

        let raw: String
        if Self.bool(args, "all", default: false) {
            raw = process.peekAll()
        } else {
            raw = process.drain(reader: reader).text
        }
        return finish(process: process, id: id, raw: raw, matched: nil)
    }

    private func finish(process: BackgroundProcess, id: String, raw: String, matched: String?,
                        status: Int32? = nil, running: Bool? = nil) -> ToolResult {
        let cleaned = PTYText.clean(raw)
        let exit = status ?? process.exitStatus
        var head: [String] = []
        if let matched { head.append("Matched \"\(matched)\" from \(id).") }
        if let exit { head.append("\(id) exited with code \(exit).") }
        else if running == false || !process.isRunning { head.append("\(id) exited.") }
        let body = cleaned.isEmpty ? "(no new output)" : Self.cap(cleaned)
        return .init(output: (head.isEmpty ? "" : head.joined(separator: " ") + "\n") + body)
    }

    static let outputCap = 16_000

    static func cap(_ s: String, limit: Int = outputCap) -> String {
        s.count > limit ? "… [truncated \(s.count - limit) chars] …\n" + String(s.suffix(limit)) : s
    }

    private static func marked(_ raw: String, _ droppedEarlier: Bool) -> String {
        droppedEarlier ? "… [earlier output dropped] …\n" + raw : raw
    }

    /// The read cursor for this chat's agent loop (its subagents share it): keyed by the owning chat as well, so
    /// two chats never consume each other's output.
    static func reader(for context: ToolContext) -> String {
        let role = context.policy.preset == .plan ? "plan" : "tool"
        return "\(context.processOwner ?? "-"):\(role)"
    }
}

public struct ProcessWriteTool: ToolExecutor {
    public static let name = "process_write"
    public static let spec = ToolSpec(
        name: name,
        description: """
            Type into a background process: answer its prompts, drive a REPL, press keys \
            in a running game. `input` is sent verbatim (add your own \\n or use enter), \
            or send a named key with `keys`: enter, ctrl-c, ctrl-d, tab, esc, up, down, \
            left, right, pgup, pgdn. Reading what it printed back is a separate \
            process_read — pass `wait` to get a short settle before returning.
            """,
        parameters: """
        {"type":"object","properties":{"id":{"type":"string","description":"Process id"},"input":{"type":"string","description":"Text to type"},"keys":{"type":"array","items":{"type":"string"},"description":"Named keys/controls, e.g. ['ctrl-c'] or ['down','enter']"},"enter":{"type":"boolean","description":"Press Enter after input"},"wait":{"type":"integer","description":"Seconds to let it react before returning (default 1)"}},"required":["id"]}
        """
    )

    public let manager: ProcessManager
    public init(manager: ProcessManager = .shared) { self.manager = manager }

    /// The bytes a terminal sends for each key. Control keys are the ASCII
    /// control codes (ctrl-<letter> = letter & 0x1F): ^C 0x03, ^D 0x04, ^Z 0x1A.
    static let keyCodes: [String: String] = [
        "enter": "\u{0D}", "return": "\u{0D}", "ctrl-c": "\u{03}", "ctrl-d": "\u{04}",
        "ctrl-z": "\u{1A}", "tab": "\u{09}", "esc": "\u{1B}", "escape": "\u{1B}",
        "up": "\u{1B}[A", "down": "\u{1B}[B", "right": "\u{1B}[C", "left": "\u{1B}[D",
        "pgup": "\u{1B}[5~", "pgdn": "\u{1B}[6~", "home": "\u{1B}[H", "end": "\u{1B}[F",
    ]

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        guard let id = Self.string(args, "id"),
              let process = manager.get(id, owner: context.processOwner) else {
            return .init(output: "Error: no such process '\(Self.string(args, "id") ?? "?")' — check process_list.")
        }
        guard process.isRunning else {
            return .init(output: "Error: \(id) already exited (code \(process.exitStatus ?? -1)). Start it again with process_start.")
        }
        let text = Self.string(args, "input") ?? ""
        var payload = text
        if Self.bool(args, "enter", default: false) { payload += "\u{0D}" }
        if let keys = JSONArgs.dictionary(args)["keys"] as? [Any] {
            for case let key as String in keys {
                guard let code = Self.keyCodes[key.lowercased()] else {
                    return .init(output: "Error: unknown key '\(key)'. Known: \(Self.keyCodes.keys.sorted().joined(separator: ", "))")
                }
                payload += code
            }
        }
        if payload.isEmpty { return .init(output: "Error: nothing to send — give input and/or keys.") }
        process.write(payload)

        let wait = Double(min(30, max(0, Self.int(args, "wait", default: 1))))
        // A short settle so the model's next process_read usually sees the
        // reaction. Deliberately does NOT touch the read cursor: the output
        // this input caused belongs to the read, not to this call.
        try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        let state = process.isRunning ? "running" : "exited(\(process.exitStatus ?? -1))"
        let sent = text.isEmpty ? keysDescription(args) : "\"\(text.prefix(80))\""
        return .init(output: "Sent \(sent) to \(id); it is \(state). Next: process_read(id:\"\(id)\") — with `until` if you are waiting for a specific line.")
    }

    private func keysDescription(_ args: JSONString) -> String {
        guard let keys = JSONArgs.dictionary(args)["keys"] as? [String] else { return "input" }
        return keys.joined(separator: "+")
    }
}

public struct ProcessStopTool: ToolExecutor {
    public static let name = "process_stop"
    public static let spec = ToolSpec(
        name: name,
        description: """
            Stop a background process: SIGTERM, then SIGKILL if it ignores it (`force`). \
            The whole process group dies, so a game engine takes its helper processes too.
            """,
        parameters: """
        {"type":"object","properties":{"id":{"type":"string","description":"Process id"},"force":{"type":"boolean","description":"SIGKILL immediately instead of SIGTERM first"}},"required":["id"]}
        """
    )

    public let manager: ProcessManager
    public init(manager: ProcessManager = .shared) { self.manager = manager }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        guard let id = Self.string(args, "id") else {
            return .init(output: "Error: id is required.")
        }
        guard manager.stop(id, kill: Self.bool(args, "force", default: false), owner: context.processOwner) else {
            return .init(output: "Error: no such process '\(id)'.")
        }
        return .init(output: "Stopped \(id).")
    }
}

public struct ProcessListTool: ToolExecutor {
    public static let name = "process_list"
    public static let spec = ToolSpec(
        name: name,
        description: "List this chat's background processes: id, state, pid, age, command. Use it to recover ids after a break or in a subagent.",
        parameters: """
        {"type":"object","properties":{}}
        """
    )

    public let manager: ProcessManager
    public init(manager: ProcessManager = .shared) { self.manager = manager }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let all = manager.all(owner: context.processOwner)
        if all.isEmpty { return .init(output: "No background processes.") }
        let lines = all.map { "- \($0.summaryLine())" }.joined(separator: "\n")
        return .init(output: "Background processes:\n\(lines)")
    }
}
