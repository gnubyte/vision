import Foundation

// MARK: - OpenAI-compatible streaming client
//
// Talks to any server that speaks the OpenAI chat-completions API
// (OpenAI, OpenRouter, Ollama `/v1`, LM Studio, vLLM/SGLang on a DGX Spark,
// llama.cpp server, ...). The engine stays provider-agnostic through the
// `LLMClient` protocol; this is the only real-network implementation.
//
// Two tool-call shapes are understood:
//   1. native `tool_calls` deltas (OpenAI, vLLM, OpenRouter, LM Studio), and
//   2. the Qwen/DeepSeek XML convention emitted inside plain text, for
//      backends that lack function-calling (see `XMLToolCalls`).

public struct OpenAIClient: LLMClient {
    public let profile: ProviderProfile
    /// Model replies: long-lived streams.
    let session: URLSession
    /// The session's certificate handling: the route's pin, and which certificate each host showed.
    private let trust: PinningDelegate
    /// Quick metadata requests (`listModels`, `modelInfo`, the SGLang probes): a small session of their own, so
    /// they never queue behind long streams on the same server and time out.
    let probeSession: URLSession
    private let probeTrust: PinningDelegate

    public init(profile: ProviderProfile, session: URLSession = .shared) {
        self.profile = profile
        var cfg = URLSessionConfiguration.default
        // Idle timeout between bytes. Generous: a local server prefilling a
        // few hundred thousand tokens sends nothing until the first token, and
        // a timeout here only means a retry (see RequestRetry) that starts the
        // prefill over. (Once the reply has started, a much shorter watchdog
        // takes over — see `streamIdleLimit`.)
        cfg.timeoutIntervalForRequest = Self.idleTimeout
        // A whole streamed reply may legitimately run for hours on a slow box.
        cfg.timeoutIntervalForResource = 24 * 3_600
        // A local server over plain http is HTTP/1.1: one connection per stream. The system default of 6 per host
        // let only six of twenty chats (and their subagents) stream at once; the rest waited silently inside
        // URLSession with the request timer running. Servers that can only run a few requests at a time are
        // queued in the app instead (see `ModelRequestGate`).
        cfg.httpMaximumConnectionsPerHost = Self.maxConnectionsPerHost
        // No disk cache. A model reply is never served twice, but the default configuration's shared URLCache still
        // stored replies in its SQLite database and fsCachedData folder (the soak test caught it: more disk
        // writes than the chat logs themselves, from twenty chats streaming).
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        // Deliberately NOT waitsForConnectivity: a server that refuses (the
        // Spark asleep, a wrong port) must fail at once so the engine's retry
        // policy can back off properly — waitsForConnectivity would park the
        // request for the resource timeout instead.
        if let stubs = Self.protocolClassesForTesting {
            cfg.protocolClasses = stubs + (cfg.protocolClasses ?? [])
        }
        (self.session, self.trust) = Self.sharedSession(cfg, pinned: profile.pinnedCertificate)
        (self.probeSession, self.probeTrust) = Self.sharedProbeSession(pinned: profile.pinnedCertificate)
    }

    /// Seconds without a byte before a request times out (and is retried).
    public static let idleTimeout: TimeInterval = 600

    /// Seconds a reply that has started may go without a byte before it is given up on and retried. The long
    /// `idleTimeout` is only for the silent prefill before the first output; a stream that stops mid-reply (a
    /// server that died, a socket left half-open by sleep or a network change) is otherwise indistinguishable from
    /// a working one for ten minutes. A test hook as much as a setting.
    nonisolated(unsafe) public static var streamIdleLimit: TimeInterval = 150

    /// What the silent-stream error's reason starts with (`FailoverClient` reads it as a timeout).
    static let silentStreamPrefix = "no data from the server for"

    /// The mid-reply limit in force per server: `streamIdleLimit`, lengthened on a server whose replies the
    /// watchdog had to cut (see `StreamIdleLimits`).
    static let idleLimits = StreamIdleLimits(cap: idleTimeout)

    /// Which server a reply's silence is judged by: its host and port, whatever the model or key.
    static func idleKey(for profile: ProviderProfile) -> String { ModelRequestGate.key(for: profile) }

    /// Connections a model session may open to one server (see `init`).
    public static let maxConnectionsPerHost = 64

    /// Test hook: URLProtocol stubs every new client's session routes through.
    nonisolated(unsafe) static var protocolClassesForTesting: [AnyClass]?

    /// Clients are made per request and per retry; they share one session
    /// per pinned certificate (all use the same settings) instead of leaking
    /// one URLSession each — a multi-day outage retries thousands of times.
    private static let sessionLock = NSLock()
    nonisolated(unsafe) private static var sessions: [String: (URLSession, PinningDelegate)] = [:]
    nonisolated(unsafe) private static var probeSessions: [String: (URLSession, PinningDelegate)] = [:]
    private static func sharedSession(_ cfg: URLSessionConfiguration, pinned: String?) -> (URLSession, PinningDelegate) {
        let pin = CertificatePin.normalized(pinned) ?? ""
        let key = (cfg.protocolClasses ?? []).map { NSStringFromClass($0) }.joined(separator: ",") + "|" + pin
        sessionLock.lock(); defer { sessionLock.unlock() }
        if let cached = sessions[key] { return cached }
        let delegate = PinningDelegate(pinned: pin.isEmpty ? nil : pin)
        let made = (URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil), delegate)
        sessions[key] = made
        ModelRequests.register(made.0)
        return made
    }

    /// The probe session for a pin: ephemeral, short timeouts, a few connections per server.
    private static func sharedProbeSession(pinned: String?) -> (URLSession, PinningDelegate) {
        let cfg = URLSessionConfiguration.ephemeral
        // Each probe sets its own (shorter) timeout; these only bound one that forgot to.
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 60
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        if let stubs = protocolClassesForTesting {
            cfg.protocolClasses = stubs + (cfg.protocolClasses ?? [])
        }
        let pin = CertificatePin.normalized(pinned) ?? ""
        let key = (cfg.protocolClasses ?? []).map { NSStringFromClass($0) }.joined(separator: ",") + "|" + pin
        sessionLock.lock(); defer { sessionLock.unlock() }
        if let cached = probeSessions[key] { return cached }
        let delegate = PinningDelegate(pinned: pin.isEmpty ? nil : pin)
        let made = (URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil), delegate)
        probeSessions[key] = made
        ModelRequests.register(made.0)
        return made
    }

    /// How many sessions exist (one per pin), for tests.
    static var sessionCount: Int { sessionLock.withLock { sessions.count } }

    /// A certificate the system doesn't trust, and that isn't this route's pin, in plain words: it fails at
    /// once (retrying can't fix it) and says which certificate it was, so the user can compare it.
    private func certificateError(_ error: Error, url: URL) -> Error {
        Self.certificateError(error, host: url.host, trust: trust)
    }

    /// Only a host whose certificate was turned down counts: a TLS connection that failed for any other reason
    /// (a dropped network mid-handshake also reads -1200) stays an ordinary error and is retried.
    static func certificateError(_ error: Error, host: String?, trust: PinningDelegate) -> Error {
        guard let failure = error as? URLError, PinningDelegate.certificateFailures.contains(failure.code),
              trust.refused(host: host), let seen = trust.fingerprint(host: host) else { return error }
        return LLMError.rejected(status: untrustedCertificateStatus,
                                 message: "The server's certificate isn't trusted (SHA-256 \(seen)).",
                                 body: "certificate not trusted", permanent: true)
    }

    /// The status an untrusted certificate is reported with (nginx's "SSL certificate error").
    public static let untrustedCertificateStatus = 495

    // MARK: LLMClient

    public func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        let client = self
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    // A server that runs only a few requests at once: wait for a slot here, where Stop ends the
                    // wait and no network timer is counting it.
                    let slot = try await ModelRequestGate.shared.acquire(for: client.profile)
                    defer { slot.release() }
                    // Another chat on this route was just told to slow down: wait with it instead of sending one
                    // more request into the limit.
                    if let hold = RouteCooldown.shared.active(RouteCooldown.key(for: client.profile)) {
                        throw LLMError.throttled(status: hold.status, retryAfter: hold.until.timeIntervalSinceNow,
                                                 body: hold.body)
                    }
                    let result = try await client.runTurn(request, onText: { delta in
                        continuation.yield(.text(delta))
                    }, onReasoning: { delta in
                        continuation.yield(.reasoning(delta))
                    })
                    // Services that want the reasoning back on later turns (see `HostedThinking`) get it kept
                    // on the turn.
                    let state = HostedThinking.replaysReasoning(client.profile)
                        ? HostedThinking.state(reasoning: result.reasoning) : nil
                    continuation.yield(.done(calls: result.calls,
                                             finish: result.finish,
                                             usage: result.usage,
                                             providerState: state))
                    continuation.finish()
                } catch let e as URLError where e.code == .cancelled {
                    // Our Stop, or the system dropping the request (which is
                    // worth retrying, not a reason to halt a queue).
                    continuation.finish(throwing: Task.isCancelled
                        ? CancellationError()
                        : LLMError.connection("the request was cancelled by the system"))
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func listModels() async throws -> [String] {
        guard let url = URL(string: profile.endpoint(path: "models")) else {
            throw LLMError.unsupported("bad base URL: \(profile.baseURL)")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        applyHeaders(&req)
        let data: Data, response: URLResponse
        do {
            (data, response) = try await probeSession.data(for: req)
        } catch {
            throw Self.certificateError(error, host: url.host, trust: probeTrust)
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw LLMError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = obj["data"] as? [[String: Any]] else {
            throw LLMError.sse("unexpected /models payload")
        }
        return arr.compactMap { $0["id"] as? String }
    }

    /// Probe the server for the active model's metadata (context window, the
    /// id it really serves, etc.).
    ///
    /// `contextWindow` is `nil` when no live source answered — deliberately:
    /// the caller applies the static fallback tables fresh each time, so a
    /// transient miss never locks a guessed window in as "learned".
    ///
    /// Sources, in order:
    ///  1. `GET /v1/models` — vLLM and SGLang both report `max_model_len` here
    ///     (1000000 for the Spark's YaRN 1M serve, 524288 for Flash at 512K).
    ///     If the configured id isn't listed but the server serves exactly one
    ///     model, that one is used (and reported as `id`): a box whose model
    ///     was swapped keeps working instead of 404ing.
    ///  2. SGLang's `/get_model_info` / `/get_server_info` (`context_len` /
    ///     `context_length`), at `/v1/…` and at the server root.
    public func modelInfo(_ model: String? = nil) async -> ModelInfo? {
        let id = model?.isEmpty == false ? model! : profile.model
        var limit: Int? = nil
        var maxOut: Int? = nil
        var resolved = id
        var served: [String] = []

        if let url = URL(string: profile.endpoint(path: "models")) {
            var req = URLRequest(url: url)
            req.timeoutInterval = 8
            applyHeaders(&req)
            if let (data, response) = try? await probeSession.data(for: req),
               let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let arr = obj["data"] as? [[String: Any]] {
                served = arr.compactMap { $0["id"] as? String }
                var hit = arr.first { ($0["id"] as? String) == id }
                    ?? arr.first { Self.matchesModel(($0["id"] as? String) ?? "", id) }
                if hit == nil, arr.count == 1 { hit = arr[0] }
                if let hit {
                    resolved = (hit["id"] as? String) ?? id
                    limit = Self.contextWindow(from: hit)
                    maxOut = hit["max_tokens"] as? Int
                }
            }
        }
        if limit == nil { limit = await sglangContextLength() }
        return ModelInfo(id: resolved, contextWindow: limit, maxTokens: maxOut, servedModels: served)
    }

    /// SGLang-specific metadata routes. They live at the server root, but the
    /// base URL usually ends in `/v1` (and behind a proxy the root may belong
    /// to something else entirely, which answers HTML — ignored), so try both.
    ///
    /// A server that answered all four without a context length isn't SGLang, and is remembered as such for a while
    /// (`notSGLang`): the probe runs at the start of a turn, and four extra round trips to a hosted API that will
    /// never answer them delayed every turn. A server that couldn't be reached isn't remembered — it may be
    /// restarting.
    private func sglangContextLength() async -> Int? {
        let key = profile.baseURL
        if Self.notSGLang.value(for: key) != nil { return nil }
        let root = Self.strippingV1(profile.baseURL)
        let candidates: [String] = [
            profile.endpoint(path: "get_model_info"), root + "/get_model_info",
            profile.endpoint(path: "get_server_info"), root + "/get_server_info",
        ]
        var allAnswered = true
        for url in candidates.compactMap(URL.init) {
            var req = URLRequest(url: url)
            req.timeoutInterval = 6
            applyHeaders(&req)
            guard let (data, response) = try? await probeSession.data(for: req) else {
                allAnswered = false
                continue
            }
            // A server error (a box swapping or loading its model answers 502/503 for a while) says nothing about
            // what the server is: don't remember it as not SGLang.
            if let http = response as? HTTPURLResponse, http.statusCode >= 500 { allAnswered = false }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let v = obj["context_len"] as? Int, v > 0 { return v }
            if let v = obj["context_length"] as? Int, v > 0 { return v }
        }
        if allAnswered { Self.notSGLang.insert(true, for: key) }
        return nil
    }

    /// Base URLs whose servers answered the SGLang routes without a context length, for ten minutes.
    static let notSGLang = BoundedCache<String, Bool>(capacity: 64, ttl: 600)

    /// A base URL with a trailing "/v1" removed, so we can hit root-level SGLang
    /// routes even when the provider was configured with the OpenAI path.
    static func strippingV1(_ baseURL: String) -> String {
        var s = baseURL
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix("/v1") { s = String(s.dropLast(3)) }
        return s
    }

    /// Match the active model name against a `/models` entry id, tolerating the
    /// common shapes: exact, "vendor/model" vs "model", and Ollama tags.
    static func matchesModel(_ entryID: String, _ requested: String) -> Bool {
        if entryID == requested { return true }
        let base = requested.components(separatedBy: "/").last ?? requested
        let entryBase = entryID.components(separatedBy: "/").last ?? entryID
        return entryID == base || entryBase == base
    }

    /// Parse the real context limit out of an overflow error body, e.g. SGLang's
    /// "This model's maximum context length is 262144 tokens; however, you
    /// requested 270000 tokens". Returns nil when the body carries no limit.
    static func overflowLimit(in body: String) -> Int? {
        let patterns = [
            // SGLang: "The input (270000 tokens) is longer than the model's context length (262144 tokens)."
            "context length \\((\\d+) tokens\\)",
            "maximum context length of (\\d+)",
            "context length of (\\d+)",
            "maximum context length is (\\d+)",
            "context length is (\\d+)",
            "exceed the maximum context length of (\\d+)",
            "max context length of (\\d+)",
            "maximum context tokens: (\\d+)",
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(body.startIndex..., in: body)
            if let m = regex.firstMatch(in: body, options: [], range: range),
               let r = Range(m.range(at: 1), in: body),
               let n = Int(body[r]), n > 0 {
                return n
            }
        }
        return nil
    }

    /// Whether an error says the request overflowed the context window without naming the limit — llama.cpp's
    /// "the request exceeds the available context size", an OpenAI-style `context_length_exceeded` code,
    /// "prompt is too long". Such an error used to pass as an ordinary HTTP 400 and end the run; as an overflow
    /// it makes the engine compact the conversation and try again.
    static func saysOverflow(_ body: String) -> Bool {
        let text = body.lowercased()
        return ["context_length_exceeded", "exceeds the available context size", "exceed the context window",
                "exceeds the context window", "prompt is too long", "context window exceeded",
                "maximum context length", "input is too long for the model"].contains { text.contains($0) }
    }

    /// The overflow an error body describes, if it describes one: with the limit when it names it, else 0.
    static func overflow(in body: String) -> LLMError? {
        if let limit = overflowLimit(in: body) { return .overflow(limit: limit, detail: body) }
        if saysOverflow(body) { return .overflow(limit: 0, detail: String(body.prefix(600))) }
        return nil
    }

    /// Pull a context-window figure out of the assorted field names servers use.
    static func contextWindow(from entry: [String: Any]) -> Int? {
        if let v = entry["context"] as? Int, v > 0 { return v }                 // Ollama
        if let v = entry["context_length"] as? Int, v > 0 { return v }          // some vLLM
        if let v = entry["max_context_length"] as? Int, v > 0 { return v }      // LM Studio
        if let v = entry["context_window"] as? Int, v > 0 { return v }          // OpenRouter
        if let v = entry["context_len"] as? Int, v > 0 { return v }             // SGLang (echoed on /models)
        if let v = entry["max_context_len"] as? Int, v > 0 { return v }         // SGLang
        if let v = entry["max_model_len"] as? Int, v > 0 { return v }           // vLLM / SGLang / llama.cpp
        // llama.cpp's own `/v1/models` entry: `meta.n_ctx` is the window it serves (`--ctx-size`). Not
        // `meta.n_ctx_train` — what the model was trained to, which the server may not have room for (the Spark's
        // qwen4-35b-a3b serve says n_ctx 262144, n_ctx_train 1048576).
        if let meta = entry["meta"] as? [String: Any], let v = meta["n_ctx"] as? Int, v > 0 { return v }
        // Not `max_total_tokens`: that is SGLang's KV-pool size, not a window.
        return nil
    }

    // MARK: One streaming turn

    struct TurnResult: Sendable {
        let text: String
        let calls: [ToolCall]
        let finish: String?
        let usage: LLMUsage?
        /// The reply's reasoning (`reasoning_content`), all of it.
        var reasoning = ""
    }

    private func runTurn(_ request: LLMRequest,
                         onText: @escaping @Sendable (String) -> Void,
                         onReasoning: @escaping @Sendable (String) -> Void = { _ in },
                         isRetry: Bool = false) async throws -> TurnResult {
        guard let url = URL(string: profile.endpoint(path: "chat/completions")) else {
            throw LLMError.unsupported("bad base URL: \(profile.baseURL)")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyHeaders(&req)
        req.httpBody = try makeBody(request)

        let bytes: URLSession.AsyncBytes, response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: req)
        } catch {
            throw certificateError(error, url: url)
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            var errData = Data()
            for try await chunk in bytes {
                errData.append(chunk)
                if errData.count > 8_000 { break }
            }
            let body = String(decoding: errData, as: UTF8.self)
            // A chat template that rejects our effort word ("Unexpected
            // reasoning effort high. Supported types are xhigh (default),
            // medium, and low.") — learn the nearest accepted word and retry.
            if !isRetry, http.statusCode == 400,
               let requested = effortWord(for: request),
               let fix = Self.effortCorrection(requested: requested, errorBody: body) {
                ReasoningEffortCache.shared.learn(route: effortRoute(request), requested: requested, accepted: fix)
                return try await runTurn(request, onText: onText, onReasoning: onReasoning, isRetry: true)
            }
            // SGLang / vLLM report a context-overflow 400 as
            // "This model's maximum context length is N tokens; however, you requested M ...".
            if let overflow = Self.overflow(in: body) { throw overflow }
            // A proxy in front of the model (nginx's client_max_body_size)
            // refusing the body: the conversation must shrink, like an overflow.
            if http.statusCode == 413 {
                throw LLMError.overflow(limit: 0, detail: "request too large for the server (HTTP 413)")
            }
            if let throttled = Self.throttle(status: http.statusCode, headers: http.allHeaderFields, body: body) {
                // Every chat on this route waits too, not just this one (see `RouteCooldown`).
                if case .throttled(let status, _, let body) = throttled,
                   let hold = Self.sharedHold(throttled, headers: http.allHeaderFields) {
                    RouteCooldown.shared.hold(RouteCooldown.key(for: profile), for: hold, status: status, body: body)
                }
                throw throttled
            }
            if http.statusCode == 429 {
                // "Slow down" with no time named: a short shared pause, so the other chats on this key don't each
                // run into the same limit a moment later.
                RouteCooldown.shared.hold(RouteCooldown.key(for: profile), for: Self.plainThrottlePause,
                                          status: 429, body: body)
            }
            throw LLMError.http(http.statusCode, body)
        }

        var stream = StreamState()

        // Once the reply has started, a stream that goes quiet for `streamIdleLimit` (longer on a server that
        // needed it: see `idleLimits`) is cancelled here and
        // retried, rather than waiting out URLSession's ten-minute timer (which also stops counting while the Mac
        // sleeps). Before the first output the long timer alone applies: that silence is the prefill.
        let idleKey = Self.idleKey(for: profile)
        let idleLimit = Self.idleLimits.limit(for: idleKey, base: Self.streamIdleLimit)
        let idle = StreamIdleWatch(limit: idleLimit)
        let inFlight = SessionTaskHandle(bytes.task)
        let watchdog = idle.watch { inFlight.cancel() }
        defer { watchdog.cancel() }

        // Assemble complete lines from raw bytes so UTF-8 sequences that
        // span chunk boundaries never break.
        var raw = Data()
        do {
            for try await byte in bytes {
                raw.append(byte)
                guard byte == 0x0A else {
                    // A very long line (a big tool call in one event) still counts as data arriving.
                    if raw.count & 0xFFF == 0 { idle.touch() }
                    continue
                }
                idle.touch()
                let line = String(decoding: raw.dropLast(), as: UTF8.self) // strip the newline
                raw.removeAll(keepingCapacity: true)
                try parseLine(line, into: &stream, onText: onText, onReasoning: onReasoning)
                // Output has started (not just a role header or a keep-alive): from now on, silence counts.
                if !stream.text.isEmpty || !stream.reasoning.isEmpty || !stream.pending.isEmpty { idle.arm() }
            }
        } catch {
            if idle.didFire, !Task.isCancelled {
                // The retry gets longer: this server may be one that holds a long tool call back until it's whole.
                Self.idleLimits.lengthen(idleKey, after: idleLimit)
                throw LLMError.sse("\(Self.silentStreamPrefix) \(Int(idleLimit.rounded())) s after the reply started")
            }
            throw error
        }
        // A server may omit the final newline.
        if !raw.isEmpty {
            try parseLine(String(decoding: raw, as: UTF8.self), into: &stream,
                          onText: onText, onReasoning: onReasoning)
        }

        // Not SSE at all: some servers ignore `stream: true` and answer with
        // one JSON completion (or a JSON error).
        if !stream.sawData, !stream.otherBody.isEmpty {
            try parsePlainBody(stream.otherBody, into: &stream, status: (response as? HTTPURLResponse)?.statusCode,
                               onText: onText)
            if stream.finish == nil {
                // Something answered, but not a model (a proxy's HTML page,
                // a wrong base URL): retrying can't fix that.
                let snippet = stream.otherBody.replacingOccurrences(of: "\n", with: " ").prefix(200)
                throw LLMError.http((response as? HTTPURLResponse)?.statusCode ?? 200,
                                    "unrecognised reply (is the base URL an OpenAI-compatible /v1?): \(snippet)")
            }
        }
        if stream.finish == "error" {
            throw LLMError.http(500, "the server ended the reply with an error")
        }
        // Every OpenAI-compatible server ends a reply with a finish_reason
        // and/or `data: [DONE]`. Neither means the connection closed mid-reply
        // (server restarted, proxy dropped it) — a failure worth retrying, not
        // a short answer.
        if !stream.sawDone && stream.finish == nil {
            throw LLMError.sse(stream.sawData ? "the reply was cut off before it finished"
                                              : "the server closed the connection without replying")
        }

        var calls = stream.pending
            .sorted { $0.key < $1.key }
            .map { entry -> ToolCall in
                ToolCall(id: entry.value.id.isEmpty ? "call-\(entry.key)" : entry.value.id,
                         name: entry.value.name,
                         arguments: entry.value.args.isEmpty ? "{}" : entry.value.args)
            }

        // Text tool-call fallback: some backends (Qwen on Ollama without
        // function-calling, llama.cpp without --jinja, vLLM without a tool
        // parser) leave the model's tool calls in the text — XML blocks or
        // Qwen's own <tool_call>{json}</tool_call>. Values written as text are
        // typed by the tool's schema on the way.
        if calls.isEmpty {
            for (i, call) in XMLToolCalls.calls(in: stream.text, tools: request.tools).enumerated() {
                calls.append(ToolCall(id: "xml-\(i)", name: call.name, arguments: call.arguments.raw))
            }
        }

        return TurnResult(text: stream.text, calls: calls, finish: stream.finish, usage: stream.usage,
                          reasoning: stream.reasoning)
    }

    /// How long every chat on a route pauses after a plain 429 that named no wait.
    static let plainThrottlePause: TimeInterval = 10

    /// How long every chat on a route pauses after a used-up quota whose server named no wait. Shorter than the
    /// fifteen minutes this chat waits (`RequestRetry.quotaWait`), which is only a guess: once someone tops the
    /// account up, a message sent again must not be refused unsent for a quarter of an hour.
    static let quotaHold: TimeInterval = 60

    /// How long a throttle holds every chat on the route: the wait the server named, else (a used-up quota) a
    /// short pause.
    static func sharedHold(_ throttled: LLMError, headers: [AnyHashable: Any], now: Date = Date()) -> TimeInterval? {
        guard case .throttled(_, let wait?, _) = throttled else { return nil }
        if let named = RequestRetry.retryAfter(headers: headers, now: now) { return min(named, RequestRetry.longestHint) }
        return min(wait, quotaHold)
    }

    /// A refused reply as a throttle with a wait, when it is one: a 429 or 503 whose headers name a wait
    /// (Retry-After, a used-up rate limit's reset), or a 429 saying the quota is used up (a long fixed wait, unless
    /// the server named a longer one). Nil for anything else, which stays an ordinary HTTP error.
    static func throttle(status: Int, headers: [AnyHashable: Any], body: String, now: Date = Date()) -> LLMError? {
        guard status == 429 || status == 503 else { return nil }
        // A used-up plan window (Kimi Code's five-hour or weekly limit): wait until it resets — the time the reply or
        // its headers name, else the window's own probe interval — past the hour a plain Retry-After is held to.
        if status == 429, let limit = RequestRetry.usageLimit(in: body, now: now) {
            let named = RequestRetry.retryAfter(headers: headers, now: now)
            let wait = min(max(named ?? 0, limit.wait), RequestRetry.longestUsageWait)
            return .throttled(status: status, retryAfter: wait, body: body)
        }
        let named = RequestRetry.retryAfter(headers: headers, now: now).map { min($0, RequestRetry.longestHint) }
        if status == 429, RequestRetry.isQuotaExhausted(body) {
            return .throttled(status: status, retryAfter: max(named ?? 0, RequestRetry.quotaWait), body: body)
        }
        guard let named else { return nil }
        return .throttled(status: status, retryAfter: named, body: body)
    }

    /// Everything one streamed reply accumulates.
    struct StreamState {
        var text = ""
        /// The reasoning deltas, joined.
        var reasoning = ""
        var usage: LLMUsage?
        var finish: String?
        var pending: [Int: (id: String, name: String, args: String)] = [:]
        /// Saw `data: [DONE]`.
        var sawDone = false
        /// Saw at least one `data:` line.
        var sawData = false
        /// Non-SSE lines (capped), for servers that answer in plain JSON.
        var otherBody = ""
    }

    func parseLine(_ rawLine: String,
                   into state: inout StreamState,
                   onText: @escaping @Sendable (String) -> Void,
                   onReasoning: @escaping @Sendable (String) -> Void) throws {
        var line = rawLine
        if line.hasSuffix("\r") { line.removeLast() }
        // SSE: only "data:" lines matter (ignore event:, id:, keepalives).
        guard line.hasPrefix("data:") else {
            if !state.sawData, !line.isEmpty, !line.hasPrefix(":"), state.otherBody.utf8.count < 2_000_000 {
                state.otherBody += line + "\n"
            }
            return
        }
        state.sawData = true
        var payload = String(line.dropFirst(5))
        if payload.hasPrefix(" ") { payload.removeFirst() }
        if payload.trimmingCharacters(in: .whitespaces) == "[DONE]" {
            state.sawDone = true
            return
        }

        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return // ignore undecodable lines (keepalive pings etc.)
        }

        // An error reported mid-stream (vLLM: {"object":"error",…}; others:
        // {"error":{…}}) — surface it instead of ending with an empty reply.
        if obj["error"] != nil || obj["choices"] == nil, let (code, message) = Self.streamError(in: obj) {
            if let overflow = Self.overflow(in: message) { throw overflow }
            throw LLMError.http(code, message)
        }

        if let u = obj["usage"] as? [String: Any],
           let p = u["prompt_tokens"] as? Int,
           let c = u["completion_tokens"] as? Int, p > 0 || c > 0 {
            state.usage = LLMUsage(promptTokens: p, completionTokens: c)
        }
        guard let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first else { return }

        if let delta = first["delta"] as? [String: Any] {
            if let r = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String), !r.isEmpty {
                state.reasoning += r
                onReasoning(r)
            }
            if let content = delta["content"] as? String, !content.isEmpty {
                state.text += content
                onText(content)
            }
            if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                for tc in toolCalls {
                    let index = (tc["index"] as? Int) ?? 0
                    var entry = state.pending[index] ?? (id: "", name: "", args: "")
                    if let id = tc["id"] as? String, !id.isEmpty { entry.id = id }
                    if let fn = tc["function"] as? [String: Any] {
                        if let name = fn["name"] as? String { entry.name = name }
                        if let args = fn["arguments"] as? String { entry.args += args }
                    }
                    state.pending[index] = entry
                }
            }
        }
        if let fr = first["finish_reason"] as? String { state.finish = fr }
    }

    /// A plain (non-streamed) JSON reply: a completion, or an error.
    func parsePlainBody(_ body: String, into state: inout StreamState, status: Int?,
                        onText: @Sendable (String) -> Void) throws {
        guard let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if obj["choices"] == nil, let (code, message) = Self.streamError(in: obj) {
            if let overflow = Self.overflow(in: message) { throw overflow }
            throw LLMError.http(code == 500 ? (status ?? 500) : code, message)
        }
        guard let choices = obj["choices"] as? [[String: Any]], let first = choices.first,
              let message = first["message"] as? [String: Any] else { return }
        if let reasoning = message["reasoning_content"] as? String { state.reasoning += reasoning }
        if let content = message["content"] as? String, !content.isEmpty {
            state.text += content
            onText(content)
        }
        if let calls = message["tool_calls"] as? [[String: Any]] {
            for (i, tc) in calls.enumerated() {
                let fn = tc["function"] as? [String: Any]
                state.pending[i] = (id: (tc["id"] as? String) ?? "",
                                    name: (fn?["name"] as? String) ?? "",
                                    args: (fn?["arguments"] as? String) ?? "")
            }
        }
        state.finish = (first["finish_reason"] as? String) ?? "stop"
        if let u = obj["usage"] as? [String: Any],
           let p = u["prompt_tokens"] as? Int, let c = u["completion_tokens"] as? Int {
            state.usage = LLMUsage(promptTokens: p, completionTokens: c)
        }
    }

    /// The status code and message of an error object, if `obj` is one.
    static func streamError(in obj: [String: Any]) -> (code: Int, message: String)? {
        func code(_ any: Any?) -> Int? {
            if let n = any as? Int { return n }
            if let s = any as? String { return Int(s) }
            return nil
        }
        if let err = obj["error"] as? [String: Any] {
            let message = (err["message"] as? String) ?? "\(err)"
            return (code(err["code"]) ?? code(err["status"]) ?? 500, message)
        }
        if let err = obj["error"] as? String {
            return (code(obj["code"]) ?? code(obj["status"]) ?? 500, err)
        }
        if (obj["object"] as? String) == "error" {
            return (code(obj["code"]) ?? 500, (obj["message"] as? String) ?? "server error")
        }
        return nil
    }

    // MARK: Request body

    /// Inserted when compaction has cut the user's own turn out of a long tool run.
    /// Qwen chat templates refuse a request that has no user message.
    static let noUserTurnNote = "(Earlier work in this conversation was summarised above. Carry on with the task.)"

    /// A tool call's arguments as the wire wants them: a JSON object. Empty or broken
    /// text (a call the model cut off or mangled) becomes `{}`. Servers that hand the
    /// arguments to a chat template as a parsed object (vLLM) fail the whole request
    /// on anything else, and would keep failing for the rest of the conversation.
    static func safeArguments(_ arguments: String) -> String {
        let trimmed = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let parsed = JSONValue(parsing: trimmed), parsed.object != nil else { return "{}" }
        return arguments
    }

    func makeBody(_ request: LLMRequest) throws -> Data {
        var messages: [[String: Any]] = []
        let model = requestModel(request)
        // Each assistant turn's reasoning goes back to the services that want it (see `HostedThinking`). DeepSeek
        // refuses a request with tools whose earlier assistant turns have none, so a turn whose reasoning is lost
        // (compaction, another route, thinking off) goes with an empty one.
        let replay = HostedThinking.replaysReasoning(profile)
        let emptyReasoning = replay && !request.tools.isEmpty
            && HostedThinking.family(of: profile, model: model) == .deepseek
        // Some OpenAI-compatible servers (SGLang on the DGX Spark, notably)
        // reject any request with more than one system message, or with one
        // anywhere but index 0 — e.g. after compaction inserts a "[Earlier
        // conversation, compacted]" note into the transcript as `.system`.
        // Collect every system-role message (the engine's own prompt plus
        // any the transcript carries) and merge them into a single leading
        // message so the wire request always has at most one, always first.
        var systemParts: [String] = []
        if !request.systemPrompt.isEmpty { systemParts.append(request.systemPrompt) }
        for m in request.messages {
            switch m.role {
            case .system:
                if let c = m.content, !c.isEmpty { systemParts.append(c) }
            case .user:
                messages.append(["role": "user", "content": userContent(for: m)])
            case .assistant:
                var msg: [String: Any] = ["role": "assistant"]
                msg["content"] = m.content ?? ""
                if replay {
                    if let reasoning = HostedThinking.reasoning(fromState: m.providerState) {
                        msg["reasoning_content"] = reasoning
                    } else if emptyReasoning {
                        msg["reasoning_content"] = ""
                    }
                }
                if let calls = m.toolCalls, !calls.isEmpty {
                    msg["tool_calls"] = calls.map { c -> [String: Any] in
                        ["id": c.id, "type": "function",
                         "function": ["name": c.name, "arguments": Self.safeArguments(c.arguments.raw)]]
                    }
                }
                messages.append(msg)
            case .tool:
                messages.append(["role": "tool",
                                 "tool_call_id": m.toolCallID ?? "",
                                 "content": m.content ?? ""])
            }
        }
        // Chat templates that look for the user's question (Qwen's, among others) refuse a
        // request that has none — and that is what a long run looks like after compaction
        // cuts inside it: the summary, then assistant and tool turns.
        if !messages.isEmpty && !messages.contains(where: { ($0["role"] as? String) == "user" }) {
            messages.insert(["role": "user", "content": Self.noUserTurnNote], at: 0)
        }
        if !systemParts.isEmpty {
            messages.insert(["role": "system", "content": systemParts.joined(separator: "\n\n")], at: 0)
        }

        var body: [String: Any] = [
            "model": model,
            "messages": messages,
            "stream": true,
        ]
        // `include_usage` is an OpenAI/OpenRouter/vLLM extension; Ollama and
        // some older servers 400 on unknown fields, so only send it for
        // OpenAI-family endpoints.
        if profile.kind == .openAI || profile.kind == .openRouter || profile.kind == .openAICompat {
            body["stream_options"] = ["include_usage": true]
        }
        // Kimi K3.1 Pro fixes its own temperature and refuses another.
        if let t = request.temperature ?? profile.temperature, !HostedThinking.fixesSampling(profile, model: model) {
            body["temperature"] = t
        }
        if let mt = request.maxTokens ?? profile.maxOutputTokens { body["max_tokens"] = mt }
        applyThinking(request, to: &body)
        if !request.tools.isEmpty {
            body["tools"] = request.tools.map { spec -> [String: Any] in
                // SGLang (Pydantic) rejects a bare "{}" string here — it must be
                // a real schema object, even for parameterless tools.
                var params: Any = ["type": "object", "properties": [String: Any]()]
                if let d = spec.parameters.data(using: .utf8),
                   let o = try? JSONSerialization.jsonObject(with: d),
                   let schema = o as? [String: Any] {
                    params = schema
                }
                return ["type": "function",
                        "function": ["name": spec.name,
                                     "description": spec.description,
                                     "parameters": params]]
            }
        }
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return data
    }

    // MARK: Thinking

    /// The level in force for a request: the request's own, else the route's.
    func thinkingLevel(for request: LLMRequest) -> ThinkingLevel? {
        request.thinking ?? profile.thinking
    }

    private func effortRoute(_ request: LLMRequest) -> String {
        "\(profile.baseURL)|\(requestModel(request))"
    }

    /// The model a request is for.
    private func requestModel(_ request: LLMRequest) -> String {
        request.model.isEmpty ? profile.model : request.model
    }

    /// The effort word that will go on the wire (after any learned remap), or
    /// nil when none is sent.
    func effortWord(for request: LLMRequest) -> String? {
        guard let level = thinkingLevel(for: request) else { return nil }
        let model = requestModel(request)
        // GLM-5.3 always thinks and has its own words for how hard (see `GLMThinking`).
        if GLMThinking.applies(to: profile, model: model) { return GLMThinking.effort(level) }
        // Kimi, DeepSeek and Fireworks have their own words too (see `HostedThinking`).
        let word: String?
        if let family = HostedThinking.family(of: profile, model: model) {
            word = HostedThinking.effort(level, family: family, model: model)
        } else {
            word = level.wireEffort
        }
        guard let word else { return nil }
        if let learned = ReasoningEffortCache.shared.accepted(route: effortRoute(request), requested: word) {
            return learned.isEmpty ? nil : learned
        }
        return word
    }

    /// Put the thinking controls on the request body.
    ///
    /// Self-hosted servers get `chat_template_kwargs` — that is how Qwen3.x,
    /// GLM and DeepSeek templates switch thinking on/off and read the effort —
    /// plus the top-level `reasoning_effort` (SGLang forwards it to the
    /// template too; vLLM's gpt-oss path reads it there). Hosted APIs only
    /// understand the top-level field, and only when thinking is on.
    func applyThinking(_ request: LLMRequest, to body: inout [String: Any]) {
        guard let level = thinkingLevel(for: request) else { return }
        let effort = effortWord(for: request)
        // A model that always thinks is never told not to (that fails the request): only how hard.
        let family = HostedThinking.family(of: profile, model: requestModel(request))
        if family == .glm {
            if let effort { body["reasoning_effort"] = effort }
            if profile.isSelfHosted && profile.kind != .ollama && profile.kind != .lmStudio, let effort {
                body["chat_template_kwargs"] = ["reasoning_effort": effort]
            }
            // Z.ai's own API: thinking on, and the earlier reasoning (sent back with each turn) kept.
            if HostedThinking.isZai(profile) { body["thinking"] = ["type": "enabled", "clear_thinking": false] }
            return
        }
        if family == .deepseek {
            body["thinking"] = ["type": level == .off ? "disabled" : "enabled"]
            if let effort { body["reasoning_effort"] = effort }
            return
        }
        if profile.isSelfHosted && (profile.kind == .openAICompat || profile.kind == .openAI || profile.kind == .openRouter) {
            var kwargs: [String: Any] = ["enable_thinking": level != .off]
            if let effort {
                kwargs["reasoning_effort"] = effort
                body["reasoning_effort"] = effort
            }
            body["chat_template_kwargs"] = kwargs
        } else if profile.kind == .ollama || profile.kind == .lmStudio {
            if level == .off { body["chat_template_kwargs"] = ["enable_thinking": false] }
            if let effort { body["reasoning_effort"] = effort }
        } else if let effort {
            body["reasoning_effort"] = effort
        }
    }

    /// Effort vocabulary, weakest → strongest, for picking the nearest word a
    /// template accepts.
    static let effortRank: [String: Int] = [
        "none": 0, "minimal": 1, "low": 2, "medium": 3, "high": 4, "xhigh": 5, "max": 6,
    ]

    /// If `errorBody` is a template rejecting `requested`, the nearest effort
    /// it accepts ("" = send none). Nil when the error is about something else.
    static func effortCorrection(requested: String, errorBody: String) -> String? {
        let lower = errorBody.lowercased()
        guard lower.contains("reasoning effort") || lower.contains("reasoning_effort") else { return nil }
        guard lower.contains(requested.lowercased()) || lower.contains("supported") || lower.contains("invalid") else { return nil }
        // Pull the accepted words from the tail ("Supported types are xhigh (default), medium, and low").
        var tail = lower
        for marker in ["supported types are", "supported values are", "supported:", "must be one of", "expected one of", "supported"] {
            if let r = lower.range(of: marker) { tail = String(lower[r.upperBound...]); break }
        }
        let words = tail.components(separatedBy: CharacterSet.alphanumerics.inverted)
        let accepted = Set(words.filter { effortRank[$0] != nil && $0 != requested.lowercased() })
        guard !accepted.isEmpty, let want = effortRank[requested.lowercased()] else { return "" }
        return accepted.min { a, b in
            let da = abs(effortRank[a]! - want), db = abs(effortRank[b]! - want)
            return da != db ? da < db : effortRank[a]! > effortRank[b]!   // tie → the stronger one
        }
    }

    /// Build the OpenAI `content` value for a user message. Plain text when
    /// there are no attachments, otherwise a multi-part array mixing text
    /// with image / file entries (images inline as base64 data-URIs).
    private func userContent(for m: LLMMessage) -> Any {
        guard let attachments = m.attachments, !attachments.isEmpty else {
            return m.content ?? ""
        }
        var parts: [[String: Any]] = []
        if let text = m.content, !text.isEmpty {
            parts.append(["type": "text", "text": text])
        }
        for a in attachments {
            switch a.kind {
            case .image:
                let b64 = a.data.base64EncodedString()
                parts.append([
                    "type": "image_url",
                    "image_url": ["url": "data:\(a.mime);base64,\(b64)"],
                ])
            case .file:
                let b64 = a.data.base64EncodedString()
                parts.append([
                    "type": "file",
                    "file": ["filename": a.name, "file_data": "data:\(a.mime);base64,\(b64)"],
                ])
            }
        }
        return parts
    }

    /// Who is calling, authorization + user-supplied custom headers on every request.
    private func applyHeaders(_ req: inout URLRequest) {
        // Vision names itself honestly (a plan like Kimi Code checks which app is calling).
        req.setValue(AppIdentity.userAgent, forHTTPHeaderField: "User-Agent")
        if let key = profile.apiKey, !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        if let headers = profile.customHeaders {
            for (k, v) in headers where !k.isEmpty {
                req.setValue(v, forHTTPHeaderField: k)
            }
        }
    }
}

// MARK: - Fallback context windows
//
// Servers that don't expose their limits (most vLLM/llama.cpp builds, older
// Ollama) fall back to these tables. Keyed on the last path component of the
// model name, so "meta-llama/Llama-3.3-70B-Instruct" and "Llama-3.3-70B-Instruct"
// both match, and an Ollama "qwen3:8b" tag resolves through its base name.

public enum FallbackContextWindow {
    /// Default when nothing else matches: 32k keeps the gauge honest without
    /// promising more than the model actually has.
    public static let defaultLimit = 32_768

    /// Exact id (last path component, Ollama tag stripped).
    private static let exact: [String: Int] = [
        "gpt-4o": 128_000, "gpt-4o-mini": 128_000, "gpt-4.1": 1_048_576,
        "gpt-4.1-mini": 1_048_576, "gpt-4.1-nano": 1_048_576, "o1": 200_000,
        "o3": 200_000, "o4-mini": 200_000, "o3-mini": 200_000,
        "qwen3:8b": 32_768, "qwen3:14b": 32_768, "qwen3:32b": 32_768,
        "qwen2.5:7b": 32_768, "qwen2.5:14b": 32_768, "qwen2.5:32b": 32_768,
        "qwen2.5-coder:7b": 32_768, "qwen2.5-coder:32b": 32_768,
        "llama3.1:8b": 131_072, "llama3.1:70b": 131_072, "llama3.2:8b": 131_072,
        "deepseek-r1:14b": 65_536, "deepseek-r1:32b": 65_536,
        "deepseek-r1:70b": 131_072, "mistral:7b": 32_768, "mixtral:8x7b": 32_768,
        // SGLang on a DGX Spark typically serves these (native windows; the
        // live /get_model_info probe corrects them when YaRN or an extended
        // context_len is configured).
        "qwen3-30b-a3b": 32_768, "qwen3-32b": 32_768, "qwen3-235b-a22b": 32_768,
        "llama3.3-70b-instruct": 131_072, "llama3.1-8b-instruct": 131_072,
        "glm-4.5": 131_072, "glm-4.5-air": 131_072, "glm-4.6": 131_072,
        // The subscription plans' models (see `PlanCatalog`).
        "glm-5.4": 1_000_000, "glm-5.3": 1_000_000, "glm-5.3-flash": 1_000_000, "glm-5": 202_752,
        "kimi-for-coding": 1_000_000, "k3-256k": 262_144, "k3.1-pro": 1_048_576, "k3.1-pro-highspeed": 1_048_576,
        "kimi-k3.1-pro": 1_048_576, "kimi-k3.1-pro-highspeed": 1_048_576, "kimi-k2.5": 262_144,
        "qwen3.7-plus": 1_000_000, "qwen3.6-plus": 1_000_000, "qwen3.5-plus": 1_000_000, "minimax-m2.5": 196_608,
        // DeepSeek's own API (deepseek-v4-pro is caught by the "deepseek-v4" prefix below).
        "deepseek-flash": 1_048_576,
        // Fireworks AI ("accounts/fireworks/models/<name>") and DigitalOcean serverless inference.
        "glm-5p3": 1_048_576, "glm-5p3-flash": 1_048_576, "kimi-k3": 1_048_576, "kimi-k3p1-pro": 1_048_576,
        "minimax-m3": 512_000, "minimax-m3p1-flash": 1_048_576, "gpt-oss-120b": 131_072,
        "openai-gpt-oss-120b": 128_000, "qwen3.8-max": 1_000_000,
    ]

    /// Prefix rules on the base name, checked after the exact table.
    private static let prefixes: [(String, Int)] = [
        ("llama-3.3-", 131_072), ("llama-3.1-", 131_072), ("llama-3.2-", 131_072),
        ("llama-4-", 1_048_576), ("llama4-", 1_048_576),
        // Qwen3.5 and later ship a 256K native window (262144); the probe
        // replaces this with the served figure (e.g. 1M under YaRN).
        ("qwen3.5", 262_144), ("qwen3.6", 262_144), ("qwen3.7", 262_144), ("qwen3.8", 262_144),
        ("qwen3.9", 262_144), ("qwen3-next", 262_144), ("qwen3-coder", 262_144),
        // Qwen4 (qwen4-35b-a3b and its family): 256K native, as the Spark Swapper serves it on every engine (vLLM,
        // SGLang, llama.cpp); the probe reports a YaRN-stretched window when one is configured.
        ("qwen4", 262_144), ("qwen-4", 262_144),
        ("qwen3", 32_768), ("qwen2.5", 32_768), ("qwen2-72b", 131_072),
        ("deepseek-r1", 65_536), ("deepseek-v3", 131_072), ("deepseek-v4", 1_048_576), ("deepseek", 65_536),
        ("gpt-4o", 128_000), ("gpt-4.1", 1_048_576), ("gpt-4", 128_000),
        ("claude-3.5", 200_000), ("claude-3", 100_000), ("claude-", 200_000),
        ("mistral-large", 131_072), ("mistral-small", 131_072),
        ("mixtral", 32_768), ("llama", 131_072), ("smollm", 131_072),
        ("glm-4.5", 131_072), ("glm-4.6", 131_072), ("glm-4", 131_072),
    ]

    /// Look up a context window for a model name, or nil if unknown.
    public static func limit(for modelID: String) -> Int? {
        // Bedrock ids ("us.anthropic.claude-sonnet-4-5-20250929-v1:0", inference-profile ARNs) carry vendor
        // and Region prefixes the tables below don't expect.
        if let bedrock = BedrockModels.contextWindow(modelID) { return bedrock }
        // "meta-llama/Llama-3.3-70B-Instruct" → "Llama-3.3-70B-Instruct" → "llama-3.3-70b-instruct"
        let base = (modelID.components(separatedBy: "/").last ?? modelID).lowercased()
        if let hit = exact[base] { return hit }
        // Ollama tags: "qwen3:8b" → try "qwen3" prefix rules, base name "qwen3".
        let noTag = (base.components(separatedBy: ":").first ?? base)
        for (prefix, limit) in prefixes where noTag.hasPrefix(prefix) { return limit }
        // Bare base without the family prefix, e.g. "8b" models already caught above;
        // last resort: the full id in the exact table.
        return exact[modelID.lowercased()]
    }
}

// MARK: - Learned reasoning-effort vocabulary

/// Per route (base URL + model), which effort word the server's template
/// actually accepts for each word we asked for — learned from its 400s so
/// the retry happens once, not on every request.
public final class ReasoningEffortCache: @unchecked Sendable {
    public static let shared = ReasoningEffortCache()
    private var map: [String: String] = [:]
    private let lock = NSLock()

    public func accepted(route: String, requested: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return map["\(route)|\(requested)"]
    }

    public func learn(route: String, requested: String, accepted: String) {
        lock.lock(); defer { lock.unlock() }
        map["\(route)|\(requested)"] = accepted
    }

    public func reset() {
        lock.lock(); defer { lock.unlock() }
        map.removeAll()
    }
}
