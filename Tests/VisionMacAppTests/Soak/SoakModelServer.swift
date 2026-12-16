import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// A real OpenAI-compatible streaming model server on 127.0.0.1 for the soak test (`SoakTests`).
///
/// Unlike `FakeModelServer` (a URLProtocol stub) this is a real TCP socket speaking HTTP/1.1 with keep-alive and
/// chunked SSE, so URLSession's per-host connection limit, its idle timeout, socket teardown and the client's SSE
/// line assembly are all exercised the way a local llama.cpp / vLLM / LM Studio server exercises them.
///
/// The script: a fresh prompt gets 0–4 rounds of tool calls (real shell commands, file reads and writes inside
/// the chat's folder), each preceded by a little streamed text, then a streamed answer at `tokensPerSecond`.
/// Faults are injected per request: HTTP 429 / 500, a connection dropped mid-stream, a 90 s stall mid-stream,
/// a 200 KB answer, a tool that prints 200 KB.
///
/// The `.pty` script drives the background-process tools instead: each turn starts a program with process_start
/// (most of them exit on their own: `sleep 2; echo done`, a short build-like loop, a command that fails at once), then
/// reads it with process_read or ends it with process_stop, and the first turn of every fifth chat starts one that is
/// left running. Every program that exits by itself is a pty whose child went away under it, the case that once left a
/// read source spinning a core and kept the pty and its descriptor for the rest of the app's life.
final class SoakModelServer: @unchecked Sendable {
    enum Script: Sendable { case mixed, pty }

    struct Faults: Sendable {
        var rate429 = 0.015
        var rate500 = 0.01
        var rateDrop = 0.015
        var rateStall = 0.004
        var stallSeconds: Double = 90
        var rateBigText = 0.02
        var rateBigToolOutput = 0.05
        static let none = Faults(rate429: 0, rate500: 0, rateDrop: 0, rateStall: 0, rateBigText: 0, rateBigToolOutput: 0)
    }

    struct Stats: Sendable {
        var connectionsAccepted = 0
        var activeConnections = 0
        var maxActiveConnections = 0
        /// Chat requests being answered right now (headers read, reply not finished).
        var activeStreams = 0
        var maxActiveStreams = 0
        var chatRequests = 0
        var otherRequests = 0
        var toolCallsSent = 0
        var answersSent = 0
        var sideRequests = 0   // no tools offered: naming, compaction summaries
        var injected429 = 0
        var injected500 = 0
        var injectedDrops = 0
        var injectedStalls = 0
        var bigTexts = 0
        var bigToolOutputs = 0
        /// `.pty` script: process_start calls sent, of them how many start a program that is meant to keep running.
        var processStarts = 0
        var processLeftRunning = 0
        var processReads = 0
        var processStops = 0
        var largestRequestBytes = 0
        var lastRequestBytes = 0
        var bytesOut = 0
        var clientGoneMidStream = 0
        /// Of those, requests without tools (chat naming, summaries) the app cancelled.
        var clientGoneSide = 0
    }

    let faults: Faults
    let script: Script
    /// Answer speed per stream; 0 = as fast as the socket takes it.
    let tokensPerSecond: Double
    /// The context window `/v1/models` reports.
    let contextWindow: Int

    private let lock = NSLock()
    private var _stats = Stats()
    private var listenFD: Int32 = -1
    private var connections: Set<Int32> = []
    private var stopped = false
    private(set) var port: UInt16 = 0

    var stats: Stats { lock.withLock { _stats } }

    init(faults: Faults = Faults(), script: Script = .mixed, tokensPerSecond: Double = 150, contextWindow: Int = 64_000) {
        self.faults = faults
        self.script = script
        self.tokensPerSecond = tokensPerSecond
        self.contextWindow = contextWindow
    }

    var baseURL: String { "http://127.0.0.1:\(port)/v1" }

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 256) == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
        var out = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &out) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        port = UInt16(bigEndian: out.sin_port)
        listenFD = fd
        let thread = Thread { [weak self] in self?.acceptLoop(fd) }
        thread.name = "soak-server-accept"
        thread.start()
    }

    func stop() {
        let open: [Int32] = lock.withLock {
            stopped = true
            return Array(connections)
        }
        if listenFD >= 0 { shutdown(listenFD, SHUT_RDWR); close(listenFD); listenFD = -1 }
        for fd in open { shutdown(fd, SHUT_RDWR) }
    }

    private func acceptLoop(_ listener: Int32) {
        while true {
            let fd = accept(listener, nil, nil)
            if fd < 0 {
                if lock.withLock({ stopped }) { return }
                if errno == EINTR || errno == ECONNABORTED { continue }
                return
            }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            lock.withLock {
                connections.insert(fd)
                _stats.connectionsAccepted += 1
                _stats.activeConnections += 1
                _stats.maxActiveConnections = max(_stats.maxActiveConnections, _stats.activeConnections)
            }
            let thread = Thread { [weak self] in
                self?.serve(fd)
                close(fd)
                self?.lock.withLock {
                    self?.connections.remove(fd)
                    self?._stats.activeConnections -= 1
                }
            }
            thread.name = "soak-server-conn"
            thread.stackSize = 512 * 1024
            thread.start()
        }
    }

    // MARK: HTTP

    private struct Request {
        var method: String
        var path: String
        var body: Data
    }

    /// Reads one request off a keep-alive connection; nil when the client closed it.
    private func readRequest(_ fd: Int32, _ buffer: inout Data) -> Request? {
        let separator = Data("\r\n\r\n".utf8)
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while buffer.range(of: separator) == nil {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return nil }
            buffer.append(chunk, count: n)
        }
        let headerEnd = buffer.range(of: separator)!
        let head = String(decoding: buffer[buffer.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var length = 0
        for line in lines {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "content-length" {
                length = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        let bodyStart = headerEnd.upperBound
        while buffer.count - (bodyStart - buffer.startIndex) < length {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return nil }
            buffer.append(chunk, count: n)
        }
        let body = buffer[bodyStart..<(bodyStart + length)]
        let request = Request(method: String(requestLine[0]), path: String(requestLine[1]), body: Data(body))
        buffer = Data(buffer[(bodyStart + length)...])
        return request
    }

    @discardableResult
    private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        var sent = 0
        let ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            while sent < data.count {
                let n = send(fd, base + sent, data.count - sent, 0)
                if n <= 0 { if errno == EINTR { continue }; return false }
                sent += n
            }
            return true
        }
        lock.withLock { _stats.bytesOut += sent }
        return ok
    }

    private func respond(_ fd: Int32, status: Int, reason: String, body: String,
                         contentType: String = "application/json", extra: String = "") -> Bool {
        let bytes = Data(body.utf8)
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(bytes.count)\r\n"
            + extra + "Connection: keep-alive\r\n\r\n"
        return sendAll(fd, Data(head.utf8) + bytes)
    }

    private func serve(_ fd: Int32) {
        var buffer = Data()
        // A connection thread lives as long as the keep-alive connection and has no run loop: without a pool per
        // request, every autoreleased JSON writer, parsed dictionary and string piles up for the thread's life
        // (the first version of this harness measured its own server's growth as the app's).
        while let request = autoreleasepool(invoking: { readRequest(fd, &buffer) }) {
            if lock.withLock({ stopped }) { return }
            if request.path.hasSuffix("/models") {
                lock.withLock { _stats.otherRequests += 1 }
                let body = #"{"object":"list","data":[{"id":"soak-model","object":"model","max_model_len":\#(contextWindow)}]}"#
                guard respond(fd, status: 200, reason: "OK", body: body) else { return }
                continue
            }
            guard request.method == "POST", request.path.hasSuffix("/chat/completions") else {
                lock.withLock { _stats.otherRequests += 1 }
                guard respond(fd, status: 404, reason: "Not Found", body: #"{"error":"not found"}"#) else { return }
                continue
            }
            lock.withLock {
                _stats.activeStreams += 1
                _stats.maxActiveStreams = max(_stats.maxActiveStreams, _stats.activeStreams)
            }
            let keepOpen = autoreleasepool { answerChat(fd, request.body) }
            lock.withLock { _stats.activeStreams -= 1 }
            if !keepOpen { return }
        }
    }

    // MARK: The script

    private struct Seen {
        var hasTools = false
        var lastRole = ""
        var lastUser = ""
        var roundsThisTurn = 0
        var workspace: String?
        /// The newest background process this turn started ("Started p12 (pid …)" in a tool result).
        var startedProcess: String?
    }

    private func look(at body: Data) -> Seen {
        var seen = Seen()
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return seen }
        seen.hasTools = !((obj["tools"] as? [Any])?.isEmpty ?? true)
        let messages = obj["messages"] as? [[String: Any]] ?? []
        seen.lastRole = messages.last?["role"] as? String ?? ""
        if let lastUserIndex = messages.lastIndex(where: { ($0["role"] as? String) == "user" }) {
            let content = messages[lastUserIndex]["content"]
            if let s = content as? String {
                seen.lastUser = s
            } else if let parts = content as? [[String: Any]] {
                seen.lastUser = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            }
            let thisTurn = messages[(lastUserIndex + 1)...]
            seen.roundsThisTurn = thisTurn.filter { ($0["role"] as? String) == "assistant" }.count
            for message in thisTurn where (message["role"] as? String) == "tool" {
                guard let text = message["content"] as? String,
                      let range = text.range(of: #"Started (p[0-9]+)"#, options: .regularExpression) else { continue }
                seen.startedProcess = String(text[range].dropFirst("Started ".count))
            }
        }
        return seen
    }

    /// Small stable hash (Swift's `hashValue` would do within one run, this one is also stable across runs).
    private static func fnv(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return h
    }

    private static let words = ["the", "agent", "checked", "workspace", "files", "and", "found", "everything",
                                "in", "order", "build", "passes", "tests", "green", "next", "step", "is", "to",
                                "refactor", "module", "carefully", "while", "keeping", "behaviour", "stable",
                                "notes", "updated", "summary", "follows", "below", "done"]

    private func text(tokens: Int, seed: UInt64) -> [String] {
        var out: [String] = []
        out.reserveCapacity(tokens)
        var x = seed | 1
        for i in 0..<tokens {
            x ^= x << 13; x ^= x >> 7; x ^= x << 17
            var w = Self.words[Int(x % UInt64(Self.words.count))]
            if i % 17 == 16 { w += ".\n\n" } else { w += " " }
            out.append(w)
        }
        return out
    }

    /// The tool call for round `round` of a turn.
    private func toolCall(round: Int, seed: UInt64) -> (name: String, args: [String: Any]) {
        let pick = Int((seed >> 8) % 100)
        let slot = Int(seed % 20)
        if Double(Int((seed >> 20) % 1000)) / 1000 < faults.rateBigToolOutput {
            lock.withLock { _stats.bigToolOutputs += 1 }
            return ("run_shell_command", ["command": "head -c 150000 /dev/urandom | base64", "description": "big output"])
        }
        switch (pick + round * 37) % 100 {
        case 0..<25: return ("run_shell_command", ["command": "echo soak-\(slot) && ls -la", "description": "list"])
        case 25..<40: return ("run_shell_command", ["command": "sleep 1 && echo slept", "description": "wait"])
        case 40..<50: return ("run_shell_command", ["command": "cat notes.txt | wc -l && date", "description": "count"])
        case 50..<68:
            let body = String(repeating: "line \(slot) of the soak file\n", count: 60)
            return ("write_file", ["file_path": "soak/out-\(slot).txt", "content": body])
        case 68..<90: return ("read_file", ["file_path": "notes.txt"])
        default: return ("list_directory", ["path": "."])
        }
    }

    /// `.pty` script: the tool calls of one turn, in order. The id a read or stop needs comes from the turn's own
    /// process_start result; when the start was refused (the chat's limit) they fall back to process_list.
    private func ptyPlan(_ seen: Seen, seed: UInt64) -> [(name: String, args: [String: Any])] {
        let chat = Self.number(after: "of chat ", in: seen.lastUser) ?? 0
        let turn = Self.number(after: "Turn ", in: seen.lastUser) ?? 1
        let id = seen.startedProcess
        func read(_ until: String, _ timeout: Int) -> (String, [String: Any]) {
            guard let id else { return ("process_list", [:]) }
            return ("process_read", ["id": id, "until": until, "timeout": timeout])
        }
        func stop() -> (String, [String: Any]) {
            guard let id else { return ("process_list", [:]) }
            return ("process_stop", ["id": id])
        }
        if turn == 0, chat % 5 == 0 {
            // Left running until the end of the run, like a dev server the user asked for.
            return [("process_start", ["command": "while :; do echo tick; sleep 5; done", "description": "watcher"]),
                    ("process_list", [:])]
        }
        switch seed % 5 {
        case 0:
            return [("process_start", ["command": "sleep 2; echo done", "description": "short job"]), read("done", 10)]
        case 1:
            let build = #"for i in 1 2 3 4 5 6; do echo "[$i/6] compiling module$i.swift"; sleep 0.4; done; echo "build ok""#
            return [("process_start", ["command": build, "description": "build"]), read("build ok", 15),
                    ("run_shell_command", ["command": "echo checked && ls", "description": "check"])]
        case 2:
            return [("process_start", ["command": "while true; do echo serving; sleep 1; done", "description": "server"]),
                    read("serving", 5), stop()]
        case 3:
            // Exits at once and is never read again: nothing but the pty itself notices it went.
            return [("process_start", ["command": "echo quick; exit 3", "description": "fails fast"])]
        default:
            // Ignores TERM, so process_stop has to follow up with KILL.
            return [("process_start", ["command": "trap '' TERM; while :; do echo stubborn; sleep 1; done",
                                       "description": "stubborn"]), stop()]
        }
    }

    private static func number(after marker: String, in text: String) -> Int? {
        guard let range = text.range(of: marker) else { return nil }
        return Int(text[range.upperBound...].prefix { $0.isNumber })
    }

    private func sseLine(_ object: [String: Any]) -> Data {
        let json = try! JSONSerialization.data(withJSONObject: object)
        return Data("data: ".utf8) + json + Data("\n\n".utf8)
    }

    private func chunk(_ payload: Data) -> Data {
        Data(String(payload.count, radix: 16).utf8) + Data("\r\n".utf8) + payload + Data("\r\n".utf8)
    }

    /// Answers one chat request. Returns false when the connection must close.
    private func answerChat(_ fd: Int32, _ body: Data) -> Bool {
        let seen = look(at: body)
        lock.withLock {
            _stats.chatRequests += 1
            _stats.lastRequestBytes = body.count
            _stats.largestRequestBytes = max(_stats.largestRequestBytes, body.count)
        }
        var rng = SystemRandomNumberGenerator()
        let roll = Double.random(in: 0..<1, using: &rng)
        // HTTP-level faults, only on requests carrying tools (the chat's own turns).
        if seen.hasTools {
            if roll < faults.rate429 {
                lock.withLock { _stats.injected429 += 1 }
                return respond(fd, status: 429, reason: "Too Many Requests",
                               body: #"{"error":{"message":"Rate limit reached, please retry","type":"rate_limit"}}"#,
                               extra: "Retry-After: 1\r\n")
            }
            if roll < faults.rate429 + faults.rate500 {
                lock.withLock { _stats.injected500 += 1 }
                return respond(fd, status: 500, reason: "Internal Server Error",
                               body: #"{"error":{"message":"upstream exploded","type":"server_error"}}"#)
            }
        }
        let dropRoll = Double.random(in: 0..<1, using: &rng)
        let stallRoll = Double.random(in: 0..<1, using: &rng)
        let willDrop = seen.hasTools && dropRoll < faults.rateDrop
        let willStall = seen.hasTools && !willDrop && stallRoll < faults.rateStall

        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n"
            + "Transfer-Encoding: chunked\r\nConnection: keep-alive\r\n\r\n"
        guard sendAll(fd, Data(head.utf8)) else { return false }

        let turnSeed = Self.fnv(seen.lastUser)
        let plan = script == .pty ? ptyPlan(seen, seed: turnSeed >> 11) : []
        let wantedRounds = script == .pty ? plan.count : Int(turnSeed % 5)        // 0…4 tool rounds this turn
        let reqSeed = turnSeed &+ UInt64(seen.roundsThisTurn) &* 0x9E3779B97F4A7C15
        let callTools = seen.hasTools && seen.roundsThisTurn < wantedRounds
        var tokens: [String]
        var big = false
        if !seen.hasTools {
            lock.withLock { _stats.sideRequests += 1 }
            tokens = text(tokens: 12, seed: reqSeed)
        } else if callTools {
            tokens = text(tokens: 30, seed: reqSeed)
        } else if Double.random(in: 0..<1, using: &rng) < faults.rateBigText {
            big = true
            lock.withLock { _stats.bigTexts += 1 }
            tokens = text(tokens: 50_000, seed: reqSeed)   // ~200 KB
        } else {
            tokens = text(tokens: 150 + Int(reqSeed % 250), seed: reqSeed)
        }

        // Stream the text: one token per delta at `tokensPerSecond` (a big answer goes in 500-token deltas).
        let perDelta = big ? 500 : 1
        // A big answer arrives 20 deltas a second (~5 s for 200 KB): a flood of text, not a 5-minute stream.
        let interval = tokensPerSecond > 0 ? (big ? 0.05 : Double(perDelta) / tokensPerSecond) : 0
        let dropAt = willDrop ? Int.random(in: 1...max(1, tokens.count / perDelta), using: &rng) : -1
        let stallAt = willStall ? Int.random(in: 1...max(1, tokens.count / perDelta), using: &rng) : -1
        var index = 0
        var deltaNumber = 0
        let start = Date()
        while index < tokens.count {
          let keepGoing: Bool = autoreleasepool {
            let piece = tokens[index..<min(tokens.count, index + perDelta)].joined()
            index += perDelta
            deltaNumber += 1
            let line = sseLine(["id": "soak", "object": "chat.completion.chunk",
                                "choices": [["index": 0, "delta": ["content": piece]]]])
            guard sendAll(fd, chunk(line)) else {
                lock.withLock { _stats.clientGoneMidStream += 1; if !seen.hasTools { _stats.clientGoneSide += 1 } }
                return false
            }
            if deltaNumber == dropAt {
                lock.withLock { _stats.injectedDrops += 1 }
                shutdown(fd, SHUT_RDWR)
                return false
            }
            return true
          }
          guard keepGoing else { return false }
          do {
            if deltaNumber == stallAt {
                lock.withLock { _stats.injectedStalls += 1 }
                Thread.sleep(forTimeInterval: faults.stallSeconds)
            }
            if interval > 0 {
                // Pace against the clock so the speed holds however slow a send was.
                let due = start.addingTimeInterval(Double(deltaNumber) * interval)
                let wait = due.timeIntervalSinceNow
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            }
            if lock.withLock({ stopped }) { return false }
          }
        }

        var tail = Data()
        let promptTokens = body.count / 4
        if callTools {
            var calls: [(String, [String: Any])]
            if script == .pty {
                let call = plan[seen.roundsThisTurn]
                calls = [call]
                lock.withLock {
                    switch call.name {
                    case "process_start":
                        _stats.processStarts += 1
                        if (call.args["description"] as? String) == "watcher" { _stats.processLeftRunning += 1 }
                    case "process_read": _stats.processReads += 1
                    case "process_stop": _stats.processStops += 1
                    default: break
                    }
                }
            } else {
                let parallel = (reqSeed >> 40) % 10 == 0   // now and then two calls in one reply
                calls = [toolCall(round: seen.roundsThisTurn, seed: reqSeed)]
                if parallel { calls.append(toolCall(round: seen.roundsThisTurn + 1, seed: reqSeed >> 3)) }
            }
            for (i, call) in calls.enumerated() {
                let args = String(decoding: try! JSONSerialization.data(withJSONObject: call.1), as: UTF8.self)
                let id = "call_\(reqSeed % 1_000_000)_\(i)"
                tail += chunk(sseLine(["choices": [["index": 0, "delta": ["tool_calls": [[
                    "index": i, "id": id, "type": "function",
                    "function": ["name": call.0, "arguments": ""]]]]]]]))
                // The arguments in three pieces, as real servers split them.
                let a = Array(args)
                let third = max(1, a.count / 3)
                var at = 0
                while at < a.count {
                    let piece = String(a[at..<min(a.count, at + third)])
                    at += third
                    tail += chunk(sseLine(["choices": [["index": 0, "delta": ["tool_calls": [[
                        "index": i, "function": ["arguments": piece]]]]]]]))
                }
            }
            lock.withLock { _stats.toolCallsSent += calls.count }
            tail += chunk(sseLine(["choices": [["index": 0, "delta": [:], "finish_reason": "tool_calls"]],
                                   "usage": ["prompt_tokens": promptTokens, "completion_tokens": tokens.count]]))
        } else {
            lock.withLock { _stats.answersSent += 1 }
            tail += chunk(sseLine(["choices": [["index": 0, "delta": [:], "finish_reason": "stop"]],
                                   "usage": ["prompt_tokens": promptTokens, "completion_tokens": tokens.count]]))
        }
        tail += chunk(Data("data: [DONE]\n\n".utf8))
        tail += Data("0\r\n\r\n".utf8)
        return sendAll(fd, tail)
    }
}
