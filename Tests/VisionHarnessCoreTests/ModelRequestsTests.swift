import XCTest
@testable import VisionHarnessCore

/// A model server that answers with headers and, optionally, some of a reply — then goes silent until the request is
/// cancelled (a server that died mid-reply, a socket left half-open by sleep), or sends the rest after a delay.
final class StallingServer: URLProtocol, @unchecked Sendable {
    struct Script: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        /// Sent at once, with the headers.
        var first = ""
        /// Sent after `delay` seconds, then the reply ends. Nil: nothing more, ever.
        var rest: String? = nil
        var delay: TimeInterval = 0
    }

    nonisolated(unsafe) static var script: (@Sendable (URLRequest) -> Script)?
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _started = 0
    nonisolated(unsafe) private static var _stopped = 0
    static var started: Int { lock.withLock { _started } }
    static var stopped: Int { lock.withLock { _stopped } }

    static func reset(_ script: @escaping @Sendable (URLRequest) -> Script) {
        lock.withLock { _started = 0; _stopped = 0 }
        self.script = script
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private let state = NSLock()
    private var finished = false

    override func startLoading() {
        Self.lock.withLock { Self._started += 1 }
        let script = Self.script?(request) ?? Script(status: 500, first: "no script", rest: "")
        var headers = ["Content-Type": "text/event-stream"]
        headers.merge(script.headers) { $1 }
        let response = HTTPURLResponse(url: request.url!, statusCode: script.status, httpVersion: "HTTP/1.1",
                                       headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !script.first.isEmpty { client?.urlProtocol(self, didLoad: Data(script.first.utf8)) }
        guard let rest = script.rest else { return }
        if script.delay <= 0 {
            finish(rest)
        } else {
            DispatchQueue.global().asyncAfter(deadline: .now() + script.delay) { [self] in finish(rest) }
        }
    }

    private func finish(_ rest: String) {
        let go = state.withLock { () -> Bool in
            guard !finished else { return false }
            finished = true
            return true
        }
        guard go else { return }
        if !rest.isEmpty { client?.urlProtocol(self, didLoad: Data(rest.utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        state.withLock { finished = true }
        Self.lock.withLock { Self._stopped += 1 }
    }

    /// One SSE content delta.
    static func delta(_ text: String) -> String {
        let json = try! JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": text]]]])
        return "data: \(String(decoding: json, as: UTF8.self))\n\n"
    }

    static let end = #"data: {"choices":[{"delta":{},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n"
}

/// Events several threads report.
private final class Recorder<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func add(_ item: T) { lock.withLock { items.append(item) } }
    var all: [T] { lock.withLock { items } }
}

final class ModelRequestsTests: XCTestCase {
    private let savedIdleLimit = OpenAIClient.streamIdleLimit

    override func setUp() {
        super.setUp()
        OpenAIClient.protocolClassesForTesting = [StallingServer.self]
    }

    override func tearDown() {
        OpenAIClient.protocolClassesForTesting = nil
        OpenAIClient.streamIdleLimit = savedIdleLimit
        StallingServer.script = nil
        RouteCooldown.shared.reset()
        OpenAIClient.idleLimits.reset()
        super.tearDown()
    }

    private func route(_ host: String, limit: Int? = nil) -> ProviderProfile {
        ProviderProfile(kind: .openAICompat, name: host, baseURL: "http://\(host)/v1", model: "m",
                        maxParallelRequests: limit)
    }

    private func collect(_ client: any LLMClient) async throws -> String {
        try await Self.collect(client)
    }

    private static func collect(_ client: any LLMClient) async throws -> String {
        let request = LLMRequest(systemPrompt: "s", messages: [.user("hi")], tools: [], model: "m")
        var text = ""
        for try await event in client.stream(request) {
            if case .text(let t) = event { text += t }
        }
        return text
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: Sessions

    func testModelSessionsAllowManyConnectionsPerHostAndProbesHaveTheirOwn() {
        let client = OpenAIClient(profile: route("spark.conn.test"))
        XCTAssertEqual(client.session.configuration.httpMaximumConnectionsPerHost, 64,
                       "twenty chats on a local HTTP/1.1 server must not queue behind six connections")
        XCTAssertFalse(client.probeSession === client.session, "probes never queue behind long streams")
        XCTAssertLessThanOrEqual(client.probeSession.configuration.timeoutIntervalForRequest, 15)
        XCTAssertLessThan(client.probeSession.configuration.timeoutIntervalForResource,
                          client.session.configuration.timeoutIntervalForResource)
        XCTAssertNil(client.probeSession.configuration.urlCache)
        // Replies are never read back from a cache, so none may be written to one: the shared disk cache stored
        // every streamed reply (the soak test measured it as more disk writes than the chat logs).
        XCTAssertNil(client.session.configuration.urlCache, "model replies must not go to the disk cache")
        XCTAssertEqual(client.session.configuration.requestCachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        // The same sessions for every client (one pair per pin), and both reachable by cancelAllInFlight.
        let again = OpenAIClient(profile: route("other.conn.test"))
        XCTAssertTrue(again.session === client.session)
        XCTAssertTrue(again.probeSession === client.probeSession)
        XCTAssertGreaterThanOrEqual(ModelRequests.registeredCount, 2)
    }

    func testProbesGoThroughTheProbeSession() async throws {
        StallingServer.reset { _ in .init(headers: ["Content-Type": "application/json"], first: #"{"data":[{"id":"m"}]}"#, rest: "") }
        let models = try await OpenAIClient(profile: route("probe.test")).listModels()
        XCTAssertEqual(models, ["m"])
    }

    // MARK: The stream watchdog

    func testAReplyThatStopsMidStreamIsGivenUpOnAfterTheIdleLimit() async throws {
        OpenAIClient.streamIdleLimit = 0.4
        StallingServer.reset { _ in .init(first: StallingServer.delta("Hel")) }   // then nothing, ever
        let started = Date()
        do {
            _ = try await collect(OpenAIClient(profile: route("stall.test")))
            XCTFail("a silent stream must not hang the turn")
        } catch let error as LLMError {
            guard case .sse(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.hasPrefix(OpenAIClient.silentStreamPrefix), why)
            XCTAssertEqual(RequestRetry.disposition(for: error), .untilAvailable, "retried like any cut-off stream")
            XCTAssertTrue(FailoverClient.isTimeout(error), "and rests a primary like a timeout")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        try await waitUntil("the request to be cancelled") { StallingServer.stopped >= 1 }
    }

    func testTheSilentPrefillBeforeTheFirstOutputIsNotCutShort() async throws {
        OpenAIClient.streamIdleLimit = 0.3
        // Headers at once, then a second of silence (the prefill), then the reply.
        StallingServer.reset { _ in .init(rest: StallingServer.delta("Hello") + StallingServer.end, delay: 1.0) }
        let text = try await collect(OpenAIClient(profile: route("prefill.test")))
        XCTAssertEqual(text, "Hello")
    }

    func testAStreamThatKeepsTalkingIsNotCutShort() async throws {
        OpenAIClient.streamIdleLimit = 0.6
        StallingServer.reset { _ in .init(first: StallingServer.delta("Hel"),
                                         rest: StallingServer.delta("lo") + StallingServer.end, delay: 0.3) }
        let text = try await collect(OpenAIClient(profile: route("steady.test")))
        XCTAssertEqual(text, "Hello")
    }

    func testAServerThatHoldsBackALongToolCallStillGetsThroughOnALaterTry() async throws {
        // Ollama and LM Studio hold a tool call back until it is complete: after "I'll write the file" nothing
        // arrives while a big write is generated. The first try may be cut by the watchdog; the next one on the same
        // server must be given longer, or the same reply is cut forever.
        OpenAIClient.streamIdleLimit = 1
        StallingServer.reset { _ in .init(first: StallingServer.delta("I'll write it"),
                                         rest: StallingServer.delta(" now") + StallingServer.end, delay: 1.5) }
        let client = OpenAIClient(profile: route("buffered.test"))
        do {
            _ = try await collect(client)
            XCTFail("the first try is cut after 1 s")
        } catch {
            guard case LLMError.sse(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.hasPrefix(OpenAIClient.silentStreamPrefix), why)
        }
        let text = try await collect(client)
        XCTAssertEqual(text, "I'll write it now", "the retry waits longer on a server that pauses this long")
        // Never longer than the prefill timer, which bounded every silence before the watchdog.
        for _ in 0..<20 { OpenAIClient.idleLimits.lengthen(OpenAIClient.idleKey(for: route("buffered.test")), after: 1_000) }
        XCTAssertEqual(OpenAIClient.idleLimits.limit(for: OpenAIClient.idleKey(for: route("buffered.test")), base: 0.3),
                       OpenAIClient.idleTimeout)
        // Another server keeps the short limit.
        XCTAssertEqual(OpenAIClient.idleLimits.limit(for: OpenAIClient.idleKey(for: route("other-buffered.test")), base: 0.3), 0.3)
    }

    // MARK: Cancelling everything after a sleep

    func testCancelAllInFlightTurnsStreamsIntoARetryableError() async throws {
        StallingServer.reset { _ in .init(first: StallingServer.delta("Hel")) }
        let client = OpenAIClient(profile: route("wake.test"))
        let outcome = Recorder<Error>()
        let task = Task {
            do { _ = try await ModelRequestsTests.collect(client) } catch { outcome.add(error) }
        }
        try await waitUntil("the request to start") { StallingServer.started >= 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        ModelRequests.cancelAllInFlight(jitter: 0...0)
        await task.value
        let error = try XCTUnwrap(outcome.all.first)
        XCTAssertFalse(error is CancellationError, "the chat didn't press Stop: \(error)")
        XCTAssertEqual(RequestRetry.disposition(for: error), .untilAvailable, "\(error)")
    }

    // MARK: Retry-After and jitter

    func testRetryAfterIsReadAsSecondsOrAnHTTPDate() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(RequestRetry.retryAfter(header: "30", now: now), 30)
        XCTAssertEqual(RequestRetry.retryAfter(header: " 2.5 ", now: now), 2.5)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        XCTAssertEqual(RequestRetry.retryAfter(header: formatter.string(from: now.addingTimeInterval(90)), now: now), 90)
        XCTAssertEqual(RequestRetry.retryAfter(header: formatter.string(from: now.addingTimeInterval(-90)), now: now), 0,
                       "a date in the past means now")
        XCTAssertNil(RequestRetry.retryAfter(header: nil, now: now))
        XCTAssertNil(RequestRetry.retryAfter(header: "soon", now: now))
        XCTAssertNil(RequestRetry.retryAfter(header: "-5", now: now))
    }

    func testRateLimitHeadersNameTheWait() {
        XCTAssertEqual(RequestRetry.retryAfter(headers: ["Retry-After": "12"]), 12)
        XCTAssertEqual(RequestRetry.retryAfter(headers: ["retry-after-ms": "1500", "Retry-After": "9"]), 1.5)
        // The reset of whichever limit is used up.
        XCTAssertEqual(RequestRetry.retryAfter(headers: ["x-ratelimit-remaining-requests": "0", "x-ratelimit-reset-requests": "6m0s",
                                                         "x-ratelimit-remaining-tokens": "100", "x-ratelimit-reset-tokens": "1s"]), 360)
        XCTAssertNil(RequestRetry.retryAfter(headers: ["x-ratelimit-remaining-requests": "5", "x-ratelimit-reset-requests": "6m0s"]))
        XCTAssertNil(RequestRetry.retryAfter(headers: [:]))
        XCTAssertEqual(RequestRetry.duration("20ms"), 0.02)
        XCTAssertEqual(RequestRetry.duration("1.5s"), 1.5)
        XCTAssertEqual(RequestRetry.duration("1h2m3s"), 3_723)
        XCTAssertNil(RequestRetry.duration("3 days"))
    }

    func testARefusalWithAWaitBecomesAThrottle() {
        guard case .throttled(429, let wait?, _)? = OpenAIClient.throttle(status: 429, headers: ["Retry-After": "7"], body: "slow down") else {
            return XCTFail("a 429 with Retry-After carries it")
        }
        XCTAssertEqual(wait, 7)
        guard case .throttled(503, 20?, _)? = OpenAIClient.throttle(status: 503, headers: ["Retry-After": "20"], body: "loading") else {
            return XCTFail("so does a 503")
        }
        XCTAssertNil(OpenAIClient.throttle(status: 503, headers: [:], body: "overloaded"), "no wait named: an ordinary HTTP error")
        XCTAssertNil(OpenAIClient.throttle(status: 400, headers: ["Retry-After": "7"], body: "bad"))
        // A used-up quota: a long fixed wait, or the server's if it names a longer one.
        let quota = #"{"error":{"code":"insufficient_quota","message":"You exceeded your current quota"}}"#
        guard case .throttled(429, let long?, _)? = OpenAIClient.throttle(status: 429, headers: [:], body: quota) else {
            return XCTFail("a used-up quota waits")
        }
        XCTAssertEqual(long, RequestRetry.quotaWait)
        XCTAssertTrue(RequestRetry.isQuotaExhausted("Usage limit reached for the 5-hour window. Resets at 14:00."))
        XCTAssertFalse(RequestRetry.isQuotaExhausted("Rate limit exceeded: too many requests per minute"))
        XCTAssertFalse(RequestRetry.isQuotaExhausted("Quota exceeded for tokens per minute; resets in 20 s"),
                       "a per-minute quota heals in seconds")
        XCTAssertFalse(RequestRetry.isQuotaExhausted("Bedrock is throttling requests (Too many tokens, please wait)"))
        // Gemini words a per-minute limit as "You exceeded your current quota" and says when to retry: not used up.
        let gemini = #"{"error":{"code":429,"message":"You exceeded your current quota, please check your plan and billing details. Quota exceeded for metric: generativelanguage.googleapis.com/generate_content_free_tier_requests, limit: 10\nPlease retry in 41.37s.","status":"RESOURCE_EXHAUSTED","details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"41s"}]}}"#
        XCTAssertFalse(RequestRetry.isQuotaExhausted(gemini), "a limit that says to retry in seconds heals in seconds")
        XCTAssertLessThan(RequestRetry.hint(for: OpenAIClient.throttle(status: 429, headers: [:], body: gemini)
                                                ?? LLMError.http(429, gemini)) ?? 0,
                          RequestRetry.quotaWait, "no fifteen-minute wait for every chat on the key")
        XCTAssertTrue(RequestRetry.isQuotaExhausted(#"{"error":{"message":"You exceeded your current quota, please check your plan and billing details.","type":"insufficient_quota"}}"#))
    }

    func testTheRetryWaitHonoursTheServerAndStaysWithinTheJitter() {
        // The backoff, spread ±20%.
        XCTAssertEqual(RequestRetry.wait(backoff: 10, after: LLMError.http(503, ""), jitter: 0.8), 8, accuracy: 1e-9)
        XCTAssertEqual(RequestRetry.wait(backoff: 10, after: LLMError.http(503, ""), jitter: 1.2), 12, accuracy: 1e-9)
        XCTAssertEqual(RequestRetry.wait(backoff: 10, after: LLMError.http(503, ""), jitter: 5), 12, accuracy: 1e-9,
                       "the spread is clamped")
        // The server's wait wins when it is longer.
        XCTAssertEqual(RequestRetry.wait(backoff: 2, after: LLMError.throttled(status: 429, retryAfter: 30, body: ""), jitter: 1), 30)
        XCTAssertEqual(RequestRetry.wait(backoff: 16, after: LLMError.throttled(status: 429, retryAfter: 3, body: ""), jitter: 1), 16)
        // A spread never goes below what the server asked for: retrying early only earns another refusal.
        XCTAssertEqual(RequestRetry.wait(backoff: 2, after: LLMError.throttled(status: 429, retryAfter: 30, body: ""), jitter: 0.8), 30)
        XCTAssertEqual(RequestRetry.wait(backoff: 2, after: LLMError.throttled(status: 429, retryAfter: 30, body: ""), jitter: 1.2), 36,
                       accuracy: 1e-9)
        // A quota error that named no time: the long wait.
        XCTAssertEqual(RequestRetry.wait(backoff: 2, after: LLMError.http(429, "insufficient_quota"), jitter: 1), RequestRetry.quotaWait)
        // An absurd Retry-After is capped.
        XCTAssertEqual(RequestRetry.wait(backoff: 2, after: LLMError.throttled(status: 429, retryAfter: 86_400, body: ""), jitter: 1),
                       RequestRetry.longestHint)
        // Instant policies (tests, `/goal` subagents) stay instant.
        XCTAssertEqual(RequestRetry.wait(backoff: 0, after: URLError(.timedOut)), 0)
        // Random spread: always within bounds, and not all the same.
        let waits = (0..<500).map { _ in RequestRetry.wait(backoff: 4, after: URLError(.timedOut)) }
        XCTAssertTrue(waits.allSatisfy { $0 >= 3.2 - 1e-9 && $0 <= 4.8 + 1e-9 })
        XCTAssertGreaterThan(Set(waits).count, 10)
    }

    func testAThrottledRouteMakesEveryChatOnItWait() async throws {
        StallingServer.reset { _ in .init(status: 429, headers: ["Retry-After": "5", "Content-Type": "application/json"],
                                         first: #"{"error":{"message":"slow down"}}"#, rest: "") }
        let profile = route("throttle.test")
        do {
            _ = try await collect(OpenAIClient(profile: profile))
            XCTFail("throttled")
        } catch {
            guard case LLMError.throttled(429, let wait?, _) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(wait, 5)
        }
        XCTAssertEqual(StallingServer.started, 1)
        // Another chat's request on the same route doesn't reach the server: it hears the wait at once.
        do {
            _ = try await collect(OpenAIClient(profile: profile))
            XCTFail("still cooling")
        } catch {
            guard case LLMError.throttled(429, let left?, let body) = error else { return XCTFail("\(error)") }
            XCTAssertGreaterThan(left, 3)
            XCTAssertLessThanOrEqual(left, 5)
            XCTAssertTrue(body.contains("slow down"))
            XCTAssertTrue(FailoverClient.failsOver(error), "a backup can take the turn meanwhile")
        }
        XCTAssertEqual(StallingServer.started, 1, "no extra request into the limit")
        // Another server is not affected.
        StallingServer.reset { _ in .init(first: StallingServer.delta("ok") + StallingServer.end, rest: "") }
        let text = try await collect(OpenAIClient(profile: route("other-throttle.test")))
        XCTAssertEqual(text, "ok")
    }

    func testAUsedUpQuotaHoldsTheOtherChatsOnlyBriefly() async throws {
        let quota = #"{"error":{"code":"insufficient_quota","message":"You exceeded your current quota"}}"#
        StallingServer.reset { _ in .init(status: 429, headers: ["Content-Type": "application/json"], first: quota, rest: "") }
        let profile = route("quota.test")
        do {
            _ = try await collect(OpenAIClient(profile: profile))
            XCTFail("quota")
        } catch {
            XCTAssertEqual(RequestRetry.hint(for: error), RequestRetry.quotaWait, "this chat waits the long wait")
        }
        // The others pause a minute, not fifteen: a resend after the account is topped up must get through.
        let hold = try XCTUnwrap(RouteCooldown.shared.active(RouteCooldown.key(for: profile)))
        XCTAssertLessThanOrEqual(hold.until.timeIntervalSinceNow, OpenAIClient.quotaHold + 1)
        // A wait the server named holds everyone that long.
        let named = OpenAIClient.throttle(status: 429, headers: ["Retry-After": "120"], body: quota)!
        XCTAssertEqual(OpenAIClient.sharedHold(named, headers: ["Retry-After": "120"]), 120)
        XCTAssertEqual(RequestRetry.hint(for: named), RequestRetry.quotaWait)
    }

    func testWhoWatchesTheCooldownIsToldOfEachNewOrLongerHold() {
        let cooldown = RouteCooldown()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let told = Recorder<String>()
        let ticket = cooldown.observe { [unowned cooldown] key in
            // It may look: the hold is in place and the lock is free.
            let left = cooldown.active(key, now: start)?.until.timeIntervalSince(start) ?? 0
            told.add("\(key) \(Int(left))")
        }
        cooldown.hold("a", for: 10, status: 429, body: "", now: start)
        cooldown.hold("a", for: 5, status: 429, body: "", now: start)    // it rests longer already
        cooldown.hold("b", for: 0, status: 429, body: "", now: start)    // no wait at all
        cooldown.hold("a", for: 20, status: 429, body: "", now: start)
        XCTAssertEqual(told.all, ["a 10", "a 20"])
        cooldown.stopObserving(ticket)
        cooldown.hold("c", for: 10, status: 429, body: "", now: start)
        XCTAssertEqual(told.all.count, 2)
    }

    // MARK: The per-host gate

    func testTheGateAdmitsInOrderAndAStoppedWaiterLeavesTheQueue() async throws {
        let gate = ModelRequestGate()
        let key = "fifo.test:80"
        let first = try await gate.acquire(key: key, limit: 1)
        let order = Recorder<String>()
        let positions = Recorder<String>()

        func waiter(_ name: String) -> Task<Void, Error> {
            Task {
                let slot = try await ModelRequestGate.$waitObserver.withValue({ ahead in
                    positions.add("\(name):\(ahead.map(String.init) ?? "go")")
                }) {
                    try await gate.acquire(key: key, limit: 1)
                }
                order.add(name)
                try await Task.sleep(nanoseconds: 20_000_000)
                slot.release()
            }
        }
        let b = waiter("b")
        try await waitUntil("b to queue") { gate.load(key: key).waiting == 1 }
        let c = waiter("c")
        try await waitUntil("c to queue") { gate.load(key: key).waiting == 2 }
        let d = waiter("d")
        try await waitUntil("d to queue") { gate.load(key: key).waiting == 3 }
        XCTAssertEqual(gate.load(key: key).running, 1)

        // Stop c while it waits: it leaves at once, and d moves up.
        c.cancel()
        do {
            try await c.value
            XCTFail("a cancelled waiter throws")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(gate.load(key: key).waiting, 2)
        XCTAssertTrue(positions.all.contains("d:1"), "\(positions.all)")

        first.release()
        try await b.value
        try await d.value
        XCTAssertEqual(order.all, ["b", "d"], "first come, first served; the stopped one never ran")
        XCTAssertTrue(positions.all.contains("b:go") && positions.all.contains("d:go"), "\(positions.all)")
        XCTAssertEqual(gate.load(key: key).running, 0)
        XCTAssertEqual(gate.load(key: key).waiting, 0)
        first.release() // a second release does nothing
        XCTAssertEqual(gate.load(key: key).running, 0)
    }

    func testSubagentsQueueBehindEveryOtherRequestAndThePositionsSaySo() async throws {
        let gate = ModelRequestGate()
        let key = "polite.test:80"
        let blocker = try await gate.acquire(key: key, limit: 1)
        let order = Recorder<String>()
        let positions = Recorder<String>()

        func waiter(_ name: String, subagent: Bool) -> Task<Void, Error> {
            Task {
                let slot = try await ModelRequestGate.$isSubagent.withValue(subagent) {
                    try await ModelRequestGate.$waitObserver.withValue({ ahead in
                        positions.add("\(name):\(ahead.map(String.init) ?? "go")")
                    }) {
                        try await gate.acquire(key: key, limit: 1)
                    }
                }
                order.add(name)
                slot.release()
            }
        }
        func position(_ name: String) -> String? { positions.all.last { $0.hasPrefix(name + ":") } }

        let sub1 = waiter("sub1", subagent: true)
        try await waitUntil("sub1 to queue") { position("sub1") == "sub1:0" }
        let sub2 = waiter("sub2", subagent: true)
        try await waitUntil("sub2 to queue") { position("sub2") == "sub2:1" }
        // The user's own chats come later and go first; the subagents hear that they moved back.
        let chat1 = waiter("chat1", subagent: false)
        try await waitUntil("chat1 to go ahead") { position("chat1") == "chat1:0" && position("sub2") == "sub2:2" }
        let chat2 = waiter("chat2", subagent: false)
        try await waitUntil("chat2 to go behind chat1") { position("chat2") == "chat2:1" && position("sub2") == "sub2:3" }
        XCTAssertEqual(position("sub1"), "sub1:2")
        XCTAssertEqual(position("chat1"), "chat1:0")
        XCTAssertEqual(gate.load(key: key).waiting, 4)

        blocker.release()
        for task in [chat1, chat2, sub1, sub2] { try await task.value }
        XCTAssertEqual(order.all, ["chat1", "chat2", "sub1", "sub2"], "first come, first served within each kind")
        for name in ["chat1", "chat2", "sub1", "sub2"] { XCTAssertEqual(position(name), name + ":go") }
        XCTAssertEqual(gate.load(key: key).running, 0)
    }

    func testChatsThatKeepAServerBusyDontHoldASubagentOffForEver() async throws {
        // Chats that ask again as soon as they are answered: there is always one of them in line.
        let gate = ModelRequestGate()
        let key = "busy.test:80"
        let blocker = try await gate.acquire(key: key, limit: 1)
        let order = Recorder<String>()
        let sub = Task {
            let slot = try await ModelRequestGate.$isSubagent.withValue(true) {
                try await gate.acquire(key: key, limit: 1)
            }
            order.add("sub")
            slot.release()
        }
        try await waitUntil("the subagent to queue") { gate.load(key: key).waiting == 1 }
        var chats: [Task<Void, Error>] = []
        for number in 1...7 {
            chats.append(Task {
                let slot = try await gate.acquire(key: key, limit: 1)
                order.add("chat\(number)")
                slot.release()
            })
            try await waitUntil("chat\(number) to queue") { gate.load(key: key).waiting == number + 1 }
        }
        blocker.release()
        try await sub.value
        for chat in chats { try await chat.value }
        XCTAssertEqual(ModelRequestGate.mostAheadOfASubagent, 4)
        XCTAssertEqual(order.all, ["chat1", "chat2", "chat3", "chat4", "sub", "chat5", "chat6", "chat7"])
        XCTAssertEqual(gate.load(key: key).running, 0)
    }

    func testAStoppedChatRequestLetsTheSubagentsBehindItMoveUp() async throws {
        let gate = ModelRequestGate()
        let key = "polite-stop.test:80"
        let blocker = try await gate.acquire(key: key, limit: 1)
        let heard = Recorder<Int?>()
        let sub = Task {
            let slot = try await ModelRequestGate.$isSubagent.withValue(true) {
                try await ModelRequestGate.$waitObserver.withValue({ heard.add($0) }) {
                    try await gate.acquire(key: key, limit: 1)
                }
            }
            slot.release()
        }
        try await waitUntil("the subagent to queue") { heard.all == [0] }
        let chat = Task { try await gate.acquire(key: key, limit: 1).release() }
        try await waitUntil("the chat to go ahead") { heard.all == [0, 1] }
        chat.cancel()
        try await waitUntil("the subagent to move up") { heard.all == [0, 1, 0] }
        blocker.release()
        try await sub.value
        XCTAssertEqual(heard.all, [0, 1, 0, nil])
    }

    func testASubagentTakesAFreeSlotLikeAnyOther() async throws {
        let gate = ModelRequestGate()
        XCTAssertFalse(ModelRequestGate.isSubagent, "a request is the chat's own unless it says otherwise")
        let slot = try await ModelRequestGate.$isSubagent.withValue(true) {
            try await gate.acquire(key: "free.test:80", limit: 1)
        }
        XCTAssertEqual(gate.load(key: "free.test:80").running, 1)
        slot.release()
    }

    func testARouteWithoutALimitNeverWaitsAndASlotDroppedUnreleasedIsGivenBack() async throws {
        let gate = ModelRequestGate()
        for _ in 0..<100 { _ = try await gate.acquire(key: "open.test:80", limit: nil) }
        XCTAssertEqual(gate.load(key: "open.test:80").running, 0, "no bookkeeping without a limit")
        do {
            _ = try await gate.acquire(key: "drop.test:80", limit: 1)  // dropped at once
        }
        XCTAssertEqual(gate.load(key: "drop.test:80").running, 0)
        let held = try await gate.acquire(key: "drop.test:80", limit: 1)
        XCTAssertEqual(gate.load(key: "drop.test:80").running, 1)
        held.release()
    }

    func testAPositionAnnouncedLateNeverOverwritesTheSlotBeingFree() {
        // Positions are announced from whichever chat released a slot, outside the gate's lock: one can land after
        // the waiter already has its slot, and must not leave "waiting for a slot" on screen for the whole reply.
        let heard = Recorder<Int?>()
        let reporter = ModelRequestGate.WaitReporter { heard.add($0) }
        reporter.report(2, stamp: 1)
        reporter.report(0, stamp: 3)
        reporter.report(1, stamp: 2)    // older news, arriving late
        reporter.finish()
        reporter.report(0, stamp: 4)    // after the slot was given: dropped
        reporter.finish()               // once
        XCTAssertEqual(heard.all, [2, 0, nil])
    }

    func testTheGateKeyIsTheServer() {
        XCTAssertEqual(ModelRequestGate.key(for: route("Spark.local:8002")), "spark.local:8002")
        XCTAssertEqual(ModelRequestGate.key(for: ProviderProfile(kind: .openAI, name: "o", baseURL: "https://api.openai.com/v1", model: "x")),
                       "api.openai.com:443")
    }

    func testTheEngineSaysWhenACallWaitsForAModelSlot() async throws {
        /// A client whose request takes a slot on a one-slot queue, the way the real clients do.
        struct GatedClient: LLMClient {
            let key: String
            func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
                let key = self.key
                return AsyncThrowingStream { continuation in
                    let task = Task {
                        do {
                            let slot = try await ModelRequestGate.shared.acquire(key: key, limit: 1)
                            defer { slot.release() }
                            continuation.yield(.text("answered"))
                            continuation.yield(.done(calls: [], finish: "stop", usage: nil))
                            continuation.finish()
                        } catch {
                            continuation.finish(throwing: error)
                        }
                    }
                    continuation.onTermination = { _ in task.cancel() }
                }
            }
            func listModels() async throws -> [String] { [] }
        }
        let key = "engine-slot-\(UUID().uuidString):80"
        let blocker = try await ModelRequestGate.shared.acquire(key: key, limit: 1)
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        let engine = Engine.autoApproving(client: GatedClient(key: key), registry: ToolRegistry(tools: []), systemPrompt: "s",
                                          config: .init(maxIterations: 2, model: "m"), workspace: root,
                                          policy: PermissionPolicy(preset: .fullAccess, workspaceRoot: root))
        let slots = Recorder<Int?>()
        let run = Task {
            try await engine.run(messages: [], userText: "hi") { event in
                if case .waitingForModelSlot(let ahead) = event { slots.add(ahead) }
            }
        }
        try await waitUntil("the call to queue") { slots.all.count == 1 }
        XCTAssertEqual(slots.all.first, .some(0), "next in line")
        blocker.release()
        let result = try await run.value
        XCTAssertEqual(result.finalText, "answered")
        XCTAssertEqual(slots.all.count, 2)
        XCTAssertEqual(slots.all.last, .some(nil), "then it has its slot")
    }

    func testStopEndsAWaitForAModelSlot() async throws {
        let profile = route("stop-slot.test", limit: 1)
        let blocker = try await ModelRequestGate.shared.acquire(for: profile)
        defer { blocker.release() }
        StallingServer.reset { _ in .init(first: StallingServer.delta("x") + StallingServer.end, rest: "") }
        let task = Task { try await ModelRequestsTests.collect(OpenAIClient(profile: profile)) }
        try await waitUntil("the request to queue") { ModelRequestGate.shared.load(key: ModelRequestGate.key(for: profile)).waiting == 1 }
        task.cancel()
        // A stopped stream ends quietly (the engine checks for Stop itself); what matters is that the wait ended.
        let text = try? await task.value
        XCTAssertEqual(text ?? "", "")
        try await waitUntil("the waiter to leave") { ModelRequestGate.shared.load(key: ModelRequestGate.key(for: profile)).waiting == 0 }
        XCTAssertEqual(ModelRequestGate.shared.load(key: ModelRequestGate.key(for: profile)).waiting, 0)
        XCTAssertEqual(StallingServer.started, 0, "nothing was sent")
    }
}

// MARK: - Failover memory shared between chats

final class SharedFailoverTests: XCTestCase {
    /// A route that always fails one way, or always answers.
    private struct Fixed: ProviderClient {
        let profile: ProviderProfile
        let error: (any Error & Sendable)?
        let counter: Recorder<Int>
        func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
            counter.add(1)
            let error = self.error
            return AsyncThrowingStream { continuation in
                if let error {
                    continuation.finish(throwing: error)
                } else {
                    continuation.yield(.text("ok"))
                    continuation.yield(.done(calls: [], finish: "stop", usage: nil))
                    continuation.finish()
                }
            }
        }
        func listModels() async throws -> [String] { [] }
        func modelInfo(_ model: String?) async -> ModelInfo? { nil }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 2_000_000)
        var now: Date { lock.withLock { current } }
        func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
    }

    private func profile(_ name: String) -> ProviderProfile {
        ProviderProfile(kind: .openAICompat, name: name, baseURL: "http://\(name.lowercased()).test/v1", model: "m")
    }

    private func run(_ client: FailoverClient) async throws {
        let request = LLMRequest(systemPrompt: "", messages: [.user("hi")], tools: [], model: "m")
        for try await _ in client.stream(request) {}
    }

    func testWhatOneChatLearnsAboutADeadPrimaryTheOthersDontPayFor() async throws {
        let clock = Clock()
        let primaryCalls = Recorder<Int>()
        let primary = profile("Hung-\(UUID().uuidString.prefix(6))")
        let key = FailoverClient.shareKey(for: primary)
        func chat() -> FailoverClient {
            FailoverClient(primary: Fixed(profile: primary, error: URLError(.timedOut), counter: primaryCalls),
                           backups: [Fixed(profile: profile("Backup"), error: nil, counter: Recorder())],
                           now: { clock.now }, shareKey: key)
        }
        try await run(chat())
        XCTAssertEqual(primaryCalls.all.count, 1)
        // A second chat (its own client) goes to the backup first.
        try await run(chat())
        XCTAssertEqual(primaryCalls.all.count, 1, "the second chat didn't wait out the hung primary again")
        // A timeout rests the primary much longer than the usual minute.
        clock.advance(FailoverClient.coolDown + 1)
        try await run(chat())
        XCTAssertEqual(primaryCalls.all.count, 1)
        clock.advance(FailoverClient.timeoutRest)
        try await run(chat())
        XCTAssertEqual(primaryCalls.all.count, 2, "tried first again once the long rest is over")
    }

    func testRestDependsOnHowThePrimaryFailed() {
        XCTAssertEqual(FailoverClient.rest(after: URLError(.timedOut)), FailoverClient.timeoutRest)
        XCTAssertEqual(FailoverClient.rest(after: LLMError.http(504, "")), FailoverClient.timeoutRest)
        XCTAssertEqual(FailoverClient.rest(after: LLMError.sse("no data from Bedrock for 150 s")), FailoverClient.timeoutRest)
        XCTAssertEqual(FailoverClient.rest(after: LLMError.connection("refused")), FailoverClient.coolDown)
        XCTAssertEqual(FailoverClient.rest(after: LLMError.http(503, "busy")), FailoverClient.coolDown)
        XCTAssertEqual(FailoverClient.rest(after: LLMError.throttled(status: 429, retryAfter: 300, body: "")), 300)
        XCTAssertEqual(FailoverClient.rest(after: LLMError.throttled(status: 429, retryAfter: 5, body: "")), FailoverClient.coolDown)
    }

    func testClientsWithoutAShareKeyKeepTheirOwnMemory() async throws {
        let primaryCalls = Recorder<Int>()
        let primary = profile("Solo-\(UUID().uuidString.prefix(6))")
        func chat() -> FailoverClient {
            FailoverClient(primary: Fixed(profile: primary, error: LLMError.connection("down"), counter: primaryCalls),
                           backups: [Fixed(profile: profile("Backup"), error: nil, counter: Recorder())])
        }
        try await run(chat())
        try await run(chat())
        XCTAssertEqual(primaryCalls.all.count, 2)
    }
}

// MARK: - Compaction that keeps working on a small window

final class CompactionBudgetTests: XCTestCase {
    func testTheBudgetStopsOnlyAfterTwoCompactionsInARowThatDidntMakeRoom() {
        var budget = CompactionBudget(ceiling: 20)
        for _ in 0..<10 {
            XCTAssertTrue(budget.allowed)
            budget.record(fits: true)
            budget.answered()
        }
        XCTAssertEqual(budget.done, 10, "well past the old fixed four, while each one makes room")
        budget.record(fits: false)
        XCTAssertTrue(budget.allowed, "one that didn't make room is forgiven")
        budget.record(fits: true)
        budget.record(fits: false)
        budget.record(fits: false)
        XCTAssertFalse(budget.allowed, "two in a row that didn't: stop")
        // The ceiling still holds.
        var capped = CompactionBudget(ceiling: 1)
        capped.record(fits: true)
        XCTAssertFalse(capped.allowed)
        XCTAssertFalse(CompactionBudget(ceiling: 0).allowed)
        XCTAssertEqual(CompactionBudget.ceiling(steps: 100), 20)
        XCTAssertEqual(CompactionBudget.ceiling(steps: 10), 4)
        XCTAssertEqual(CompactionBudget.ceiling(steps: nil), .max, "a run without a step cap compacts for as long as it helps")
    }

    func testToolResultsTakeOnlyTheirShareOfASmallWindow() {
        let none = Engine.toolResultBudget(contextWindow: nil)
        XCTAssertEqual(none.head + none.tail, 40_000)
        let big = Engine.toolResultBudget(contextWindow: 1_000_000)
        XCTAssertEqual(big.head + big.tail, 40_000)
        let small = Engine.toolResultBudget(contextWindow: 32_768)
        XCTAssertEqual(small.head + small.tail, Int(32_768.0 * 4 * 0.12))
        XCTAssertGreaterThan(small.head, small.tail, "more of the start than the end")
        let tiny = Engine.toolResultBudget(contextWindow: 2_000)
        XCTAssertEqual(tiny.head + tiny.tail, 6_000)
    }

    func testTheResultsOfOneStepShareTheWindow() {
        func total(_ window: Int?, _ calls: Int) -> Int {
            let budget = Engine.toolResultBudget(contextWindow: window, calls: calls)
            return budget.head + budget.tail
        }
        XCTAssertEqual(total(32_768, 1), Int(32_768.0 * 4 * 0.12), "a single call has what it always had")
        XCTAssertEqual(total(32_768, 3), Int(32_768.0 * 4 * 0.12), "three fit in 40% as they are")
        XCTAssertEqual(total(32_768, 8), Int(32_768.0 * 4 * 0.4) / 8)
        XCTAssertLessThanOrEqual(8 * total(32_768, 8), Int(32_768.0 * 4 * 0.4))
        XCTAssertEqual(total(32_768, 200), 2_000, "never so little that it says nothing")
        XCTAssertEqual(total(1_000_000, 8), 40_000)
        XCTAssertEqual(total(nil, 8), 40_000, "nothing is known about the window")
    }

    /// A model that calls `echo` with a large argument on every step, then stops.
    private final class Busy: LLMClient, @unchecked Sendable {
        private let lock = NSLock()
        private var left: Int
        private let size: Int
        init(steps: Int, size: Int = 6_000) { left = steps; self.size = size }
        func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
            let more: Bool = lock.withLock {
                left -= 1
                return left >= 0
            }
            return AsyncThrowingStream { continuation in
                if more {
                    let args = #"{"text":""# + String(repeating: "x", count: self.size) + #""}"#
                    continuation.yield(.done(calls: [ToolCall(id: UUID().uuidString, name: EchoTool.name, arguments: args)],
                                             finish: "tool_calls", usage: nil))
                } else {
                    continuation.yield(.text("all done"))
                    continuation.yield(.done(calls: [], finish: "stop", usage: nil))
                }
                continuation.finish()
            }
        }
        func listModels() async throws -> [String] { [] }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func bump() { lock.withLock { n += 1 } }
        var value: Int { lock.withLock { n } }
    }

    private func run(steps: Int, size: Int = 6_000, systemPrompt: String = "system",
                     hook: @escaping @Sendable ([LLMMessage]) -> [LLMMessage]) async throws -> (RunResult, Int) {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vision-budget-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let count = Counter()
        let engine = Engine(client: Busy(steps: steps, size: size), registry: ToolRegistry(tools: [EchoTool()]), systemPrompt: systemPrompt,
                            config: .init(maxIterations: steps + 2, toolTimeout: 5, model: "m", contextWindow: 8_000),
                            workspace: root, policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root),
                            permissionGate: { _, _, _ in true },
                            compaction: { _, messages in
                                count.bump()
                                return hook(messages)
                            })
        let result = try await engine.run(messages: [], userText: "go", sink: { _ in })
        return (result, count.value)
    }

    func testALongRunOnASmallWindowKeepsCompactingWhileItHelps() async throws {
        // Each compaction folds everything but the last step into a short summary: it makes room every time.
        let (result, compactions) = try await run(steps: 40) { messages in
            [.system("SUMMARY")] + Array(messages.suffix(2))
        }
        XCTAssertEqual(result.finalText, "all done")
        XCTAssertGreaterThan(compactions, 4, "the old fixed limit of four would have run out mid-task")
        XCTAssertLessThanOrEqual(compactions, CompactionBudget.ceiling(steps: 42))
    }

    func testCompactionThatCantMakeRoomStopsAfterTwoTries() async throws {
        // A "summary" as big as what it replaced: it shortens the list but never gets under the trigger.
        let (result, compactions) = try await run(steps: 20) { messages in
            [.system("SUMMARY " + String(repeating: "s", count: 30_000))] + Array(messages.suffix(2))
        }
        XCTAssertEqual(result.finalText, "all done")
        XCTAssertEqual(compactions, 2, "two fruitless compactions, then no more summariser calls")
    }

    func testCompactionThatFreesALotKeepsGoingEvenAboveTheTrigger() async throws {
        // A system prompt that alone sits near the trigger (a big tool list on a small window): no compaction gets
        // back under it, but each one frees a good share of the window and buys more steps.
        let (result, compactions) = try await run(steps: 30, size: 2_000,
                                                  systemPrompt: String(repeating: "p", count: 22_000)) { messages in
            [.system("SUMMARY")] + Array(messages.suffix(2))
        }
        XCTAssertEqual(result.finalText, "all done")
        XCTAssertGreaterThanOrEqual(compactions, CompactionBudget.ceiling(steps: 32),
                                    "compactions that free room are not fruitless: only the ceiling stops them")
    }
}
